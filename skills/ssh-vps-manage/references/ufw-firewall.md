# UFW 防火墙管理（SSH 执行版）

用户不需要自己操作。用户说「给某台 VPS 开个端口 / 看下防火墙 / 封个 IP / 开启或关闭防火墙」时，由 agent 通过本 skill 的 SSH 通道在目标机上执行并回报。

## When to Use

- 查看 / 新增 / 删除 UFW 规则、放行端口（单个或范围）
- 拉黑 / 放行某个 IP
- 安装、开启、关闭 UFW

不适用：已在用自定义 iptables/nftables 规则的机器（先确认，别直接装 UFW；若是 UFW + 原生 nftables 双防火墙，按下方“多防火墙叠加”一节收敛）。

## 接入

先按本 skill 拿别名与密钥（`~/.ssh/vps.config` 别名、每机独立密钥 `~/.ssh/vps-keys/<alias>` 或兼容旧密钥 `~/.ssh/vps`；端口见该别名 `Port`，以 `vps.config` / `sshd -T` 为准。例如：

```bash
SKILL_DIR=/path/to/ssh-vps-manage   # 改成实际安装目录
VPS_SH="$SKILL_DIR/scripts/ssh-vps.sh"
bash "$VPS_SH" connect <alias> 'ufw status verbose'
```

所有改动前先只读查看当前状态。

## 先看现状（必做）

```bash
ufw status verbose 2>&1 || echo 'ufw 未安装'
ufw status numbered 2>&1 || true
sshd -T 2>/dev/null | awk 'tolower($1)=="port"{print "ssh_port=" $2}'
```

如果机器上已有手写的 iptables / nftables 规则，或开着 Docker：

```bash
iptables -S 2>/dev/null | head -30
nft list ruleset 2>/dev/null | head -30
```

这类机器**不要直接 `ufw enable`**（两套规则会叠加，Docker publish 的端口也不受 ufw 管），先向用户说明并确认。

## 多防火墙叠加：检测与统一到 UFW（实测）

UFW 在 nftables 后端下通常只生成 `ip filter` / `ip6 filter` 表；如果 `nft list tables` 里还有 `inet filter` 等其他原生表，说明存在**独立于 UFW 的另一层防火墙**。原生 `table inet filter` 若有 `hook input ... policy drop` 且只显式放行旧端口，会先于或独立于 UFW 丢弃新端口包——此时 `ufw allow <新端口>` 看似成功，外部仍然连不上。

### 检测（每次巡检/改端口前）

```bash
systemctl is-active ufw nftables firewalld 2>/dev/null
systemctl is-enabled ufw nftables firewalld 2>/dev/null
nft list tables 2>/dev/null
nft list ruleset 2>/dev/null | head -120
ufw status verbose 2>/dev/null
```

判定：
- `table ip filter` / `table ip6 filter`：UFW 或 iptables-nft 管理，正常
- 额外出现 `table inet filter`、自定义 `table ip ...` 等，且含 `hook input ... policy drop` → **重点检查是否只放行旧 SSH/业务端口**
- `nftables.service` enabled 且 `/etc/nftables.conf` 存在自定义 input drop 链 → 改端口前必须同步处理，不能只改 UFW

`ssh-vps.sh port` 已内置预检：发现原生 nftables input drop 链未放行新端口会提前中止，不改 sshd；切换成功后自动清理 UFW 旧端口规则；失败回滚时撤销新端口规则并恢复旧端口规则。

### 统一收敛到 UFW 的安全步骤

适用于“已有 UFW，但还有一套简单原生 nftables input drop 链”的机器（例如只放行 SSH 和单一业务端口）：

1. 备份原配置并确认 UFW 规则完整（IPv4 + IPv6）：
   ```bash
   cp -a /etc/nftables.conf /root/nftables.conf.ufw-migration-$(date +%Y%m%d-%H%M%S)
   ufw status verbose
   ```
   确认 UFW 已放行 SSH 新端口、所有业务端口；默认 `deny incoming` / `allow outgoing`，`IPV6=yes`。
2. **不要直接 `systemctl stop nftables`**：其 `ExecStop=/usr/sbin/nft flush ruleset` 会把 UFW 的表一起清掉。先只删除自定义原生表：
   ```bash
   nft list tables
   nft delete table inet filter   # 换成实际自定义表名；不要删 ip/ip6 filter
   ```
3. 禁止开机加载 nftables 配置：
   ```bash
   systemctl disable nftables.service
   systemctl mask nftables.service
   mv /etc/nftables.conf /etc/nftables.conf.disabled
   ```
   保留 `/root/nftables.conf.ufw-migration-*` 备份，必要时可回滚。
4. 重载 UFW 并复核：
   ```bash
   ufw reload
   nft list tables          # 期望只剩 table ip filter / table ip6 filter
   ufw status verbose
   systemctl is-enabled nftables.service   # 期望 masked
   systemctl is-active nftables.service    # 重启后应为 inactive
   ss -ltnp | grep sshd
   ```
5. 本机与外部同时验证新 SSH 端口、旧端口关闭、业务端口可达；然后重启一次确认 `nftables` 不会重新加载且 SSH/业务仍可连。
6. 若需要保留 nftables 为主防火墙，则不要做本节收敛，改走 `nftables.conf` 维护并同步更新 UFW，保持与其余机器管理策略一致即可。

## 安装

```bash
apt-get update -qq && apt-get install -y ufw
```

## 常用操作

| 操作 | 命令 |
| --- | --- |
| 查看规则 | `ufw status verbose` / `ufw status numbered` |
| 放行端口 | `ufw allow 80/tcp`、`ufw allow 8000:8010/tcp`、`ufw allow 443/udp`（不写协议则 tcp+udp 都放行） |
| 按编号删除 | `ufw delete <编号>`（会提示确认） |
| 拉黑 IP | `ufw deny from 203.0.113.66` |
| 放行 IP | `ufw allow from 203.0.113.66` |
| 开启 | `ufw --force enable` |
| 关闭 | `ufw disable` |
| 恢复默认策略 | `ufw default deny incoming && ufw default allow outgoing` |

- 批量改动前备份：`cp -a /etc/ufw /root/ufw-backup-$(date +%F-%H%M%S)`
- UFW 的编号规则里 IPv4 和 IPv6 是两条；删端口时记得核对两条是否都已删除。

## 开启防火墙的安全流程（防失联）

1. 先查出当前 SSH 端口（每台端口不同，见 vps.config 或 `sshd -T`）：`sshd -T | awk 'tolower($1)=="port"{print $2}'`
2. **先放行 SSH 端口**：`ufw allow <port>/tcp`
3. 如需 Web：`ufw allow 80/tcp && ufw allow 443/tcp`（或一条 `ufw allow 80,443/tcp`，等价）
4. 再开启：`ufw --force enable`
5. **用全新连接复验 SSH 仍能登录**（不要依赖复用连接）：通过本 skill 新开/探测，或本地 `ssh -o ControlMaster=no -o ControlPath=none ...`；确认成功才算完成。
6. 报结果时给出 `ufw status verbose` 和当前 SSH 端口。

## 验证

- 每次变更后：`ufw status numbered` 核对规则确实存在/消失
- 开启后：新 SSH 连接成功；需要时从外部测目标端口（`nc -vz` 或更强）
- 关闭后：`ufw status` 应为 `Status: inactive`

## 常见坑

- 没先放行 SSH 端口就 enable → 把自己关在外面，只能进商家控制台救。
- Docker 容器 publish 的端口会绕过 UFW，UFW 看不到也拦不住；查暴露面用 `ss -ltnp` 和外部实测，不要只信 `ufw status`。
- 已有自定义 iptables/nftables 的机器不要硬开 UFW。
- **UFW active 不等于规则生效**：若同时存在原生 nftables input drop 链，只放行 UFW 不够；按“多防火墙叠加”一节先检查 `nft list tables` / `nft list ruleset`，必要时统一到 UFW。
- 改 SSH 端口后旧 UFW 规则不会自动消失：确认 `ufw status verbose` 里旧端口规则已删除，避免残留放行。
- 删除编号前先 `ufw status numbered` 看清编号，别闭眼删 1。
