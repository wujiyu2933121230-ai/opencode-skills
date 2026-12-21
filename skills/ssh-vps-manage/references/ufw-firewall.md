# UFW 防火墙管理（SSH 执行版）

用户不需要自己操作。用户说「给某台 VPS 开个端口 / 看下防火墙 / 封个 IP / 开启或关闭防火墙」时，由 agent 通过本 skill 的 SSH 通道在目标机上执行并回报。

## When to Use

- 查看 / 新增 / 删除 UFW 规则、放行端口（单个或范围）
- 拉黑 / 放行某个 IP
- 安装、开启、关闭 UFW

不适用：已在用自定义 iptables/nftables 规则的机器（先确认，别直接装 UFW）；主机安全审计走本 skill 的 `references/security-audit.md`。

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
3. 如需 Web：`ufw allow 80,443/tcp`（80/443 各放行一次：`ufw allow 80/tcp && ufw allow 443/tcp`）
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
- 删除编号前先 `ufw status numbered` 看清编号，别闭眼删 1。
