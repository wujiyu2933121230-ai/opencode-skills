# 全新 VPS 初始化流程（SSH 执行版）

用户不需要自己执行任何命令。用户说「把新买的 VPS 初始化 / 新机器接入并配置好 / 给这台新机做初始化」时，由 agent 通过本 skill 的 SSH 通道按固定顺序完成并逐项验收。

## When to Use

- 刚交付的 Debian / Ubuntu 新机（只有初始 root 密码或已有一把可登录密钥，常见初始端口 22）
- 换商家、换 IP 或整机替换后的新机第一次接管；老机也可按同一清单补齐（先在只读预检里分辨哪些已经生效，已生效的步骤跳过，不要重做）

不适用：清盘重装系统不在本 skill 范围（由商家控制台/镜像完成，或另找专用文档）；部署具体业务见 `references/caddy-management.md`、`references/docker-management.md`。

## 开始前一次问清（不要边做边问）

- 别名（ASCII）、IP、当前 SSH 端口（默认 22）、root 初始密码或已有密钥
- 是否改 SSH 端口（默认改，随机 20000–29999）；改端口前提醒：云厂商安全组/外部防火墙需放行新端口
- 是否开 UFW（默认开，只放行 SSH；要建站再额外放行 80/443）
- 是否用固定 DNS（默认按本 skill 混合策略）、是否关闭 IPv6（默认不动）
- 是否建 Swap（默认按内存大小建议）、是否开 BBR（默认推荐海外机开）
- 是否有业务依赖 IPv6、或当前正通过 IPv6 登录

## 固定顺序

| 步骤 | 动作 | 验收 | 参考 |
| --- | --- | --- | --- |
| 1 | 登记别名、生成并下发该机专属密钥 | `status <alias>` 为 online，且用 `~/.ssh/vps-keys/<alias>` | 本文件 + SKILL.md 接入流程 |
| 2 | 关密码登录（`lock`） | `sshd -T` 生效为 `passwordauthentication no`，新连接密码被拒 | SKILL.md `lock` 契约 |
| 3 | 换随机高端口（`port`） | 新端口全新连接可登、旧端口关闭、`vps.config` 端口已更新 | SKILL.md `port` 契约 |
| 4 | UFW 放行 SSH 并开启 | `ufw status verbose` 含 SSH 端口，全新连接仍可登 | `references/ufw-firewall.md` |
| 5 | DNS（+ 可选 IPv6 / 地址优先） | `getent hosts deb.debian.org` 能解析，`/etc/resolv.conf` 符合策略 | `references/vps-dns-ipv6.md` |
| 6 | 时区北京时间 + NTP 同步 | `timedatectl`：Asia/Shanghai、synchronized yes、NTP active | `references/vps-time-swap.md` |
| 7 | Swap（可选） | `swapon --show` 有 `/swapfile`、`free -m` 可见、fstab 只有一条 | `references/vps-time-swap.md` |
| 8 | BBR（可选，推荐） | `bbr-tune.sh check` 返回 0、`ss -ti` 新连接出现 bbr | `references/bbr-tuning.md` |
| 9 | 收尾验收与回报 | 下方清单逐项真实回读 | — |

```bash
export SKILL_DIR="/path/to/ssh-vps-manage"   # 改成实际安装目录
export VPS_SH="$SKILL_DIR/scripts/ssh-vps.sh"
```

## 0. 只读预检（首次登录后，不改任何东西）

```bash
bash "$VPS_SH" connect <alias> 'hostname; grep -E "^(PRETTY_NAME|VERSION_ID)=" /etc/os-release'
bash "$VPS_SH" connect <alias> 'systemd-detect-virt; findmnt -n -o SOURCE /; free -m; df -m /'
bash "$VPS_SH" connect <alias> 'ip -6 route show default; timedatectl show -p Timezone --value'
bash "$VPS_SH" connect <alias> 'sshd -T | grep -Ei "^(port|passwordauthentication|permitrootlogin|pubkeyauthentication) "'
bash "$VPS_SH" connect <alias> 'ufw status verbose 2>&1 || true; iptables -S 2>/dev/null | head -20; nft list ruleset 2>/dev/null | head -20'
```

- 容器环境（`systemd-detect-virt` 为 `lxc`/`openvz`/`docker`/`containerd`）先停下回报：端口、防火墙、BBR 在容器里行为不同。
- 已有自定义 iptables/nftables 规则或开着 Docker 的机器不要直接开 UFW，先按 `references/ufw-firewall.md` 向用户说明。
- 记下当前 SSH 端口与 `sshd -T` 实际值，后续每一步都以实读为准，不靠猜。

## 1. 接入：别名 + 该机专属密钥（add）

全新机器用初始密码（密码走 stdin 或环境变量，不进命令行、不进报告）：

```bash
printf '%s\n' "$PW" | bash "$VPS_SH" add <alias> <ip> --port 22 --password-stdin
# 或：VPS_SSH_PASSWORD=... bash "$VPS_SH" add <alias> <ip> --port 22
bash "$VPS_SH" status <alias>
```

- `add` 对全新别名自动生成 `~/.ssh/vps-keys/<alias>`、下发公钥并做无复用探针；期望 `status <alias>` 返回 online。
- 对端已有公钥时不要带密码：先按 SKILL.md「已有密钥直接接入」验证密钥可登，再 `bash "$VPS_SH" add <alias> <ip> --port <port> --user root`。

## 2. 关密码登录（lock）→ 3. 换端口（port）

- 顺序固定为 `lock` → `port`：两个命令内部都会先跑无复用探针，失败自动中止/回滚；不要先手工编辑 `sshd_config` 或 `vps.config`。
- 执行 `port` 前必须先向用户确认云安全组/外部防火墙已放行新端口；脚本会自动尝试放行 `ufw`/`firewalld`，`nftables` 需要手动放行。
- 外部登录端口与远端 `sshd` 实际监听端口不一致（商家 NAT 映射/CGNAT）时，按 SKILL.md 的两支策略处理，不要强改内部端口。

```bash
bash "$VPS_SH" lock <alias>
bash "$VPS_SH" port <alias>        # 省略端口 → 随机 20000–29999
```

验收（全部要真实回读/实测）：

```bash
bash "$VPS_SH" connect <alias> 'sshd -T | grep -Ei "^(port|passwordauthentication|permitrootlogin) "'
# 期望：port = vps.config 里该别名的新端口；passwordauthentication no；permitrootlogin prohibit-password(或 without-password)

# 密码登录被拒实测（全新连接、禁用复用）：
ssh -F ~/.ssh/vps.config -i ~/.ssh/vps-keys/<alias> -o ControlMaster=no -o ControlPath=none \
  -o PubkeyAuthentication=no -o PreferredAuthentications=password root@<ip> 'true'
# 期望：Permission denied (publickey)
```

## 4. 防火墙（UFW）

```bash
bash "$VPS_SH" connect <alias> 'ufw allow <当前SSH端口>/tcp && ufw --force enable && ufw status verbose'
```

- 严格先放行 SSH 端口再 `enable`；只有确定要建站才加 `ufw allow 80,443/tcp`，不预开无关端口。
- 已有 Docker 或手写 iptables/nftables 的机器别直接开，先回报。
- 验收：`ufw status verbose` 里 SSH 端口是 ALLOW；另起全新连接执行 `bash "$VPS_SH" status <alias>` 仍为 online。

## 5. DNS / IPv6 / 地址优先

- 按 `references/vps-dns-ipv6.md` 写 `/etc/resolv.conf`：固定的主 Cloudflare `1.1.1.1`、备 Google `8.8.8.8`；仅当 `ip -6 route show default` 有输出时才追加 v6 上游。写前留备份，写后 `getent hosts deb.debian.org` 必须成功，否则立即恢复。
- IPv6 默认不动；用户明确要求关闭且当前 SSH/业务不依赖 v6 时，才按参考文档关闭。地址优先（`/etc/gai.conf`）只在用户明确要求时改。

## 6. 时区与时间

```bash
bash "$VPS_SH" connect <alias> 'timedatectl set-timezone Asia/Shanghai && timedatectl set-ntp true'
```

- 没有 chrony/systemd-timesyncd 的机器按 `references/vps-time-swap.md` 安装 chrony 并同步。
- 验收：`timedatectl` 显示 `Time zone: Asia/Shanghai (CST, +0800)`、`System clock synchronized: yes`、`NTP service: active`。

## 7. Swap（默认建；用户拒绝或磁盘不足则跳过并说明）

- 大小按预检内存：≤1G → 1G；1–2G → 2G；>2G → 4G；磁盘可用空间不足「大小 + 256MB」就不建。
- 按 `references/vps-time-swap.md` 创建 `/swapfile`（权限 600）、fstab 只留一条；swappiness 设 10–30（常用 10）。
- 验收：`swapon --show` 出现 `/swapfile` 且大小正确、`free -m` 的 Swap 非 0、`grep -c '^/swapfile ' /etc/fstab` 为 1。

## 8. BBR（可选，海外机推荐）

```bash
bash "$VPS_SH" push <alias> "$SKILL_DIR/scripts/bbr-tune.sh" /usr/local/sbin/bbr-tune.sh \
  --check 'test -f /usr/local/sbin/bbr-tune.sh'
bash "$VPS_SH" connect <alias> 'bash /usr/local/sbin/bbr-tune.sh status'
bash "$VPS_SH" connect <alias> 'bash /usr/local/sbin/bbr-tune.sh apply'
bash "$VPS_SH" connect <alias> 'bash /usr/local/sbin/bbr-tune.sh check'
```

- 先 `status` 给用户看现状再 `apply`；不换内核、不上 BBRv3。
- `default_qdisc = fq` 只对之后新建网卡生效，当前网卡重启后才是 fq；不要手工 `tc qdisc replace`（会顶掉限速规则）。
- 验收：`check` 返回 0；`ss -ti | grep -m3 bbr` 在新建连接里出现 bbr。

## 9. 收尾验收与回报（逐项真实回读，不许只凭命令退出码）

```bash
bash "$VPS_SH" status <alias>                    # 期望 online（无复用探针）
bash "$VPS_SH" connect <alias> 'sshd -T | grep -Ei "^(port|passwordauthentication|permitrootlogin|pubkeyauthentication|kbdinteractiveauthentication) "'
bash "$VPS_SH" connect <alias> 'ufw status verbose; cat /etc/resolv.conf; timedatectl; swapon --show; free -m'
```

回报必须写清：

- 系统版本与内核；别名、IP、端口、登录方式（仅密钥）
- `sshd -T` 实际生效值；密码登录被拒的实测结果
- UFW 是否开启、放行了哪些端口
- DNS 写入内容与解析验证；IPv6 开关/地址优先状态（没改也写明没动）
- 时区与同步状态、Swap 大小与 swappiness
- BBR 是否开启及 `check` 结果
- 未做/待用户确认项（云安全组、80/443、后续业务部署等）

## 严禁事项

- 不清盘重装系统、不换内核。
- 云安全组没放行新端口就执行 `port`；没先放行 SSH 端口就 `ufw --force enable`。
- 改 `authorized_keys`、sshd 配置或端口后，用复用连接（ControlMaster）当复验依据。
- 把密码、私钥内容写进命令行参数、日志或聊天正文。
- 跳过只读预检直接改配置；跳过用户确认直接改端口、关闭 IPv6 或开 UFW。
