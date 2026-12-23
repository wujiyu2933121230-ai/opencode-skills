# 全新 VPS 初始化流程（SSH 执行版）

用户不需要自己执行任何命令。用户说「把新买的 VPS 初始化 / 新机器接入并配置好 / 给这台新机做初始化」时，由 agent 通过本 skill 的 SSH 通道按固定顺序完成并逐项验收。

## When to Use

- 刚交付的 Debian / Ubuntu 新机（只有初始 root 密码或已有一把可登录密钥，常见初始端口 22）
- 换商家、换 IP 或整机替换后的新机第一次接管；老机也可按同一清单补齐（先在只读预检里分辨哪些已经生效，已生效的步骤跳过，不要重做）

不适用：清盘重装系统不在本 skill 范围（由商家控制台/镜像完成，或另找专用文档）；部署具体业务见 `references/caddy-management.md`、`references/docker-management.md`。

## 开始前一次问清（不要边做边问）

- 别名（ASCII）、IP、当前 SSH 端口（初始未改过通常是 22）、root 初始密码或已有密钥
- 是否改 SSH 端口（默认改，随机 20000–29999）；改端口前提醒：云厂商安全组/外部防火墙需放行新端口
- 是否开 UFW（默认开，只放行 SSH；要建站再额外放行 80/443）
- 是否用固定 DNS（默认按本 skill 混合策略）、是否关闭 IPv6（默认不动）
- 是否建 Swap（默认按内存大小建，可跳过）、是否开 BBR（默认推荐海外机开）
- 是否有业务依赖 IPv6、或当前正通过 IPv6 登录

## 固定顺序

| 步骤 | 动作 | 验收 | 参考 |
| --- | --- | --- | --- |
| 0 | 本地依赖检查（运行 skill 的电脑） | `ssh`/`ssh-keygen`/`python3`/`expect` 可用；缺 `expect` 时走手工公钥路径 | 本文件 + SKILL.md 运行依赖 |
| 1 | 登记别名、生成并下发该机专属密钥 | `status <alias>` 为 online，且用 `~/.ssh/vps-keys/<alias>` | 本文件 + SKILL.md 接入流程 |
| 2 | 只读预检（不改任何东西） | 已记录系统/端口/内存/防火墙/IPv6 现状 | 本文件 |
| 3 | 安装远端基础工具（git、python3、常用诊断工具） | 验收命令无 `missing:` 行；`apt-get` 无报错 | 本文件 |
| 4 | 关密码登录（`lock`） | `sshd -T` 生效为 `passwordauthentication no`、`kbdinteractiveauthentication no`，新连接密码被拒 | SKILL.md `lock` 契约 |
| 5 | 换随机高端口（`port`） | 新端口全新连接可登、旧端口关闭、`vps.config` 端口已更新 | SKILL.md `port` 契约 |
| 6 | UFW 放行 SSH 并开启 | `ufw status verbose` 含 SSH 端口，全新连接仍可登 | `references/ufw-firewall.md` |
| 7 | DNS（+ 可选 IPv6 / 地址优先） | `getent hosts deb.debian.org` 能解析，`/etc/resolv.conf` 符合策略 | `references/vps-dns-ipv6.md` |
| 8 | 时区北京时间 + NTP 同步 | `timedatectl`：Asia/Shanghai、synchronized yes、NTP active | `references/vps-time-swap.md` |
| 9 | Swap（默认建，可跳过） | `swapon --show` 有 `/swapfile`、`free -m` 可见、fstab 只有一条 | `references/vps-time-swap.md` |
| 10 | BBR（可选，推荐） | `bbr-tune.sh check` 返回 0、`ss -ti` 新连接出现 bbr | `references/bbr-tuning.md` |
| 10b | initcwnd 32（默认开启，与 BBR 配套） | `initcwnd-tune.sh check` 返回 0、v4/v6 默认路由均带 `initcwnd 32 initrwnd 32`、单元 enabled | 本文件 10b |
| 11 | 收尾验收与回报 | 下方清单逐项真实回读 | — |

```bash
export SKILL_DIR="/path/to/ssh-vps-manage"   # 改成实际安装目录
export VPS_SH="$SKILL_DIR/scripts/ssh-vps.sh"
```

## 0. 本地依赖（在运行 skill 的电脑上）

```bash
for c in bash ssh ssh-keygen expect; do
  command -v "$c" >/dev/null 2>&1 || echo "missing: $c"
done
py=""
for c in python3 python; do
  command -v "$c" >/dev/null 2>&1 && "$c" -c 'print(1)' >/dev/null 2>&1 && { py="$c"; break; }
done
[ -n "$py" ] || echo "missing: python3/python (need a working Python 3)"
```

- `python3`（或 `python`）：`ssh-vps.sh` 读写 `vps.config` 必需；缺失时 `add`/`lock`/`port` 等配置命令会直接报错（仅随机端口有纯 bash 兜底）。Debian/Ubuntu 装 `python3` 即可，不需要 `python-is-python3`（脚本会按 `python3` → `python` 顺序探测可用解释器）。
- `expect`：`add --password-stdin` / `sync-key --password-stdin` 用初始密码下发公钥必需；缺失时改用「已有密钥直接接入」或先 `add` 生成密钥、再手工把 `~/.ssh/vps-keys/<alias>.pub` 追加到远端 `authorized_keys`。
- 安装示例：Debian/Ubuntu 本地 `sudo apt-get update && sudo apt-get install -y openssh-client python3 expect`；macOS `brew install expect`（`ssh`/`python3` 系统自带）；Windows 建议 WSL，或在 Git Bash 用真实 Python 并手工追加公钥（Git Bash 默认无 `expect`）。
- `sshpass` 可选，仅 `sshpass -e` 手工兜底路径会用到；端口测速/延迟专题需要本地 `curl`。

## 1. 接入：别名 + 该机专属密钥（add）

全新机器用初始密码（密码走 stdin 或环境变量，不进命令行、不进报告）：

```bash
printf '%s\n' "$PW" | bash "$VPS_SH" add <alias> <ip> --port <当前端口> --password-stdin
# 或：VPS_SSH_PASSWORD=... bash "$VPS_SH" add <alias> <ip> --port <当前端口>
bash "$VPS_SH" status <alias>
```

- `add` 对全新别名自动生成 `~/.ssh/vps-keys/<alias>`、追加公钥并做无复用探针（不改远端 sshd/防火墙等配置）；期望 `status <alias>` 返回 online。
- 对端已有公钥时不要带密码：先按 SKILL.md「已有密钥直接接入」验证密钥可登，再 `bash "$VPS_SH" add <alias> <ip> --port <当前端口> --user root`。
- 未 `add` 之前不能对这台机器用 `connect <alias>`（别名查不到会退回旧共享密钥 `~/.ssh/vps`，新装环境通常没有这把钥匙）。

## 2. 只读预检（add 之后，不改任何东西）

```bash
bash "$VPS_SH" connect <alias> 'hostname; grep -E "^(PRETTY_NAME|VERSION_ID)=" /etc/os-release'
bash "$VPS_SH" connect <alias> 'systemd-detect-virt; findmnt -n -o SOURCE /; free -m; df -m /'
bash "$VPS_SH" connect <alias> 'ip -6 route show default; timedatectl show -p Timezone --value'
bash "$VPS_SH" connect <alias> 'sshd -T | grep -Ei "^(port|passwordauthentication|permitrootlogin|pubkeyauthentication) "'
bash "$VPS_SH" connect <alias> 'ufw status verbose 2>&1 || true; command -v ufw || echo ufw-not-installed; systemctl is-enabled ufw nftables firewalld 2>/dev/null || true; iptables -S 2>/dev/null | head -20; nft list tables 2>/dev/null; nft list ruleset 2>/dev/null | head -60'
```

- 容器环境（`systemd-detect-virt` 为 `lxc`/`openvz`/`docker`/`containerd`）先停下回报：端口、防火墙、BBR 在容器里行为不同。
- 已有自定义 iptables/nftables 规则或开着 Docker 的机器不要直接开 UFW，先按 `references/ufw-firewall.md` 向用户说明。
- **检查防火墙是否多层叠加**：`nft list tables` 若除 `ip filter` / `ip6 filter` 外还有 `inet filter` 等原生表，且含 `hook input ... policy drop`，说明存在独立于 UFW 的防火墙层；必须确认新 SSH/业务端口在该层也放行，或按 `references/ufw-firewall.md` 统一收敛到 UFW。
- 记下当前 SSH 端口与 `sshd -T` 实际值（含 `permitrootlogin` 现值），后续每一步都以实读为准，不靠猜。

## 3. 安装远端基础工具（只读预检之后）

```bash
bash "$VPS_SH" connect <alias> 'apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl wget gnupg git python3 python3-pip python-is-python3 python3-venv unzip zip jq nano htop tmux dnsutils lsof rsync mtr-tiny traceroute tree ncdu ufw && apt-get clean'
bash "$VPS_SH" connect <alias> 'for c in git curl wget gpg python python3 pip3 unzip zip jq nano htop tmux dig lsof rsync mtr traceroute tree ncdu ufw; do command -v "$c" >/dev/null || echo "missing: $c"; done; echo tools-check-done'
```

- 安装内容：`git`、`python3`（含 `python-is-python3`、`pip`、`venv`）、`curl`/`wget`/`ca-certificates`、`gnupg`、压缩工具、`jq`、编辑器 `nano`，以及 `htop`/`tmux`/`dnsutils`/`lsof`/`rsync`/`mtr-tiny`/`traceroute`/`tree`/`ncdu` 等诊断工具；`ufw` 也在这里一次装好。**不装 `sudo`**（直接 root），编辑器固定 `nano`。
- 后续 Caddy 官方源与 Docker 官方脚本需要的 `curl`/`gnupg`/`ca-certificates` 已包含在内；最小化 Debian/Ubuntu 镜像常缺这些包。
- 适用系统：Debian 13（默认目标；Ubuntu 22.04+ 同理）。`python-is-python3` 从 Debian 11 / Ubuntu 20.04 才提供，更老的 EOL 系统不支持本流程。
- 安装前确认根分区可用空间 ≥ 300MB（实测最小 Debian 装完并清缓存约 230MB）；空间不足就先问用户，不要硬装。这些是命令行工具，不是后台服务，平时不占内存。
- 本流程要求 root 登录（`add` 用 `--user root`）：`lock`/`port` 的远端脚本在非 root 且没有 `sudo` 时会直接报错。预检若发现当前用户不是 root，先切 root 或提前装好 `sudo` 再继续；下面的 apt 命令按 root 直接执行，不加 `sudo`。
- 若 `apt-get update` 解析失败，先按 `references/vps-dns-ipv6.md` 检查 `/etc/resolv.conf`。
- `chrony` 不放进第 3 步的安装列表（会与 `systemd-timesyncd` 冲突），按步骤 8 的条件安装；Docker/Caddy 本体仍按各自专题文档安装。
- 验收：上面命令无 `missing:` 输出（只看到 `tools-check-done`）；`apt-get` 无报错。若预检发现 Docker/自定义 iptables/nftables，仍按 `references/ufw-firewall.md` 确认后再启用 UFW。

## 4. 关密码登录（lock）

```bash
bash "$VPS_SH" lock <alias>
```

- 命令内部会先跑无复用探针，失败自动中止/回滚，并挂 180s 看门狗防失联；不要先手工编辑 `sshd_config`。
- `lock` 只把 `PasswordAuthentication`、`KbdInteractiveAuthentication`、`ChallengeResponseAuthentication` 设为 `no` 并保持 `PubkeyAuthentication yes`，**不改 `PermitRootLogin`**。商家镜像常见 `permitrootlogin yes`，这不算失败：密码/键盘交互认证已全关，root 仍只能走密钥。验收时照实记录它当前的值，不要要求它变成 `prohibit-password`。

验收（全部要真实回读/实测）：

```bash
bash "$VPS_SH" connect <alias> 'sshd -T | grep -Ei "^(passwordauthentication|kbdinteractiveauthentication|pubkeyauthentication|permitrootlogin) "'
# 期望：passwordauthentication no；kbdinteractiveauthentication no；pubkeyauthentication yes；permitrootlogin 保持原值（yes 也可接受，照实记录）
# 注：ChallengeResponseAuthentication 在较新的 OpenSSH 里已是弃用别名，sshd -T 不再输出，不用等它出现。

# 密码登录被拒实测（用别名让 vps.config 提供端口/user；全新连接、禁用复用；BatchMode 避免等待输入）：
ssh -F ~/.ssh/vps.config -o ControlMaster=no -o ControlPath=none -o BatchMode=yes \
  -o PubkeyAuthentication=no -o PreferredAuthentications=password <alias> true
# 判读括号里的服务端剩余认证方式：
#   Permission denied (publickey).          → 锁成功（服务端只提供公钥，OpenSSH 9.2 实测输出带句号）
#   Permission denied (publickey,password). → 锁没生效（服务端仍提供 password，回查 sshd -T 与 sshd_config.d 优先级）
```

## 5. 换端口（port）

```bash
bash "$VPS_SH" port <alias>        # 省略端口 → 随机 20000–29999
```

- 执行前必须先向用户确认云安全组/外部防火墙已放行新端口；脚本会自动尝试放行 `ufw`/`firewalld`。**若存在原生 nftables input drop 链，`port` 会预检；新端口未在该链放行会提前中止（不改 sshd），先更新 nft 配置/统一到 UFW 再重试。**
- 切换成功后脚本会自动删除 UFW 中旧 SSH 端口规则，并在看门狗回滚时恢复旧端口规则；仍应按下面验收确认旧端口和旧规则都消失。
- 外部登录端口与远端 `sshd` 实际监听端口不一致（商家 NAT 映射/CGNAT）时，按 SKILL.md 的两支策略处理，不要强改内部端口。

验收：

```bash
grep -A3 '^Host <alias>$' ~/.ssh/vps.config | grep -E '^[[:space:]]*(HostName|Port|User)'
# 期望：Port 已更新为新端口（与下一步 sshd -T 的 port 一致）
bash "$VPS_SH" status <alias>      # 无复用探针：期望 online
bash "$VPS_SH" connect <alias> 'ss -ltnp | grep sshd; sshd -T | grep -Ei "^port "; ufw status verbose 2>/dev/null || true'
# 期望：sshd 只在新的随机端口监听，旧端口不再监听且 UFW 中无旧端口 ALLOW 规则
```

- 旧端口是否关闭只看远端 `ss -ltnp | grep sshd`（`ss -ltn | grep sshd` 永远为空，不要据此判断）；外部再从本地测一次旧端口不可达。

## 6. 防火墙（UFW）

```bash
bash "$VPS_SH" connect <alias> 'ufw allow <当前SSH端口>/tcp && ufw --force enable && ufw status verbose'
```

- `ufw` 已在步骤 3 安装；若跳过该步，先 `command -v ufw >/dev/null || (apt-get update -qq && apt-get install -y ufw)`。
- `<当前SSH端口>` 是上一步换好的新端口（没换端口就是 `sshd -T` 里的 port）。
- 严格先放行 SSH 端口再 `enable`；只有确定要建站才加 `ufw allow 80,443/tcp`，不预开无关端口。
- 已有 Docker 或手写 iptables/nftables 的机器别直接开，先回报。
- **UFW 验收还要确认没有另一层防火墙抢先生效**：
  ```bash
  nft list tables 2>/dev/null           # 期望只看到 table ip filter / table ip6 filter
  systemctl is-enabled nftables.service 2>/dev/null || true   # 期望 masked/disabled；若要用 nftables 则需逐项对齐端口
  ```
  若存在原生 `inet filter` / 自定义 input drop 链，按 `references/ufw-firewall.md` 统一到 UFW 或同步放行端口，不能只信 `ufw status`。
- 验收：`ufw status verbose` 里 SSH 端口是 ALLOW；另起全新连接 `ssh -F ~/.ssh/vps.config -o ControlMaster=no -o ControlPath=none <alias> true` 成功；`failed` 为 0。

## 7. DNS / IPv6 / 地址优先

- 按 `references/vps-dns-ipv6.md` 写 `/etc/resolv.conf`：固定的主 Cloudflare `1.1.1.1`、备 Google `8.8.8.8`；仅当 `ip -6 route show default` 有输出时才追加 v6 上游。写前留备份，写后 `getent hosts deb.debian.org` 必须成功，否则立即恢复。
- IPv6 默认不动；用户明确要求关闭且当前 SSH/业务不依赖 v6 时，才按参考文档关闭。地址优先（`/etc/gai.conf`）只在用户明确要求时改。

## 8. 时区与时间

```bash
bash "$VPS_SH" connect <alias> 'timedatectl set-timezone Asia/Shanghai && timedatectl set-ntp true'
```

- 没有 chrony/systemd-timesyncd 的机器按 `references/vps-time-swap.md` 安装 chrony 并同步（chrony 故意未放进步骤 3，避免与 systemd-timesyncd 冲突）。
- 验收：`timedatectl` 显示 `Time zone: Asia/Shanghai (CST, +0800)`、`System clock synchronized: yes`、`NTP service: active`。

## 9. Swap（默认建；用户拒绝或磁盘不足则跳过）

- 大小按预检内存：≤1G → 1G；1–2G → 2G；>2G → 4G；磁盘可用空间不足「大小 + 256MB」就不建。
- 按 `references/vps-time-swap.md` 创建 `/swapfile`（权限 600）、fstab 只留一条；swappiness 设 10–30（常用 10）。
- 验收：`swapon --show` 出现 `/swapfile` 且大小正确、`free -m` 的 Swap 非 0、`grep -c '^/swapfile ' /etc/fstab` 为 1。

## 10. BBR（可选，海外机推荐）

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

## 10b. initcwnd 32（默认开启）

```bash
bash "$VPS_SH" push <alias> "$SKILL_DIR/scripts/initcwnd-tune.sh" /usr/local/sbin/initcwnd-tune.sh \
  --check 'test -f /usr/local/sbin/initcwnd-tune.sh'
bash "$VPS_SH" connect <alias> 'bash /usr/local/sbin/initcwnd-tune.sh apply'
bash "$VPS_SH" connect <alias> 'bash /usr/local/sbin/initcwnd-tune.sh check'
```

- 给 IPv4 / IPv6 默认路由设 `initcwnd 32 initrwnd 32`（默认 10 包 → 32 包，约 48KB），只加速新建连接的起步（高 RTT 线路每连接省约 1 个 RTT），不影响吞吐/重传；由 `initcwnd-tune.service`（oneshot）开机重放。
- 不改 qdisc/sysctl，不与 BBR/限速冲突；`initcwnd-tune.sh revert` 可撤（撤后 `ip -4/-6 route show default` 应不再带 `initcwnd/initrwnd`，再跑 `check` 返回非 0 / MISMATCH，单元已移除）。
- 老机补齐同样适用（先只读 `status`；已有 32 的跳过）。
- 验收：`check` 返回 0；`ip -4 route show default` 与 `ip -6 route show default`（有 v6 时）都带 `initcwnd 32 initrwnd 32`；`systemctl is-enabled initcwnd-tune.service` 为 enabled。

## 11. 收尾验收与回报（逐项真实回读，不许只凭命令退出码）

```bash
bash "$VPS_SH" status <alias>                    # 期望 online（无复用探针）
bash "$VPS_SH" connect <alias> 'sshd -T | grep -Ei "^(port|passwordauthentication|kbdinteractiveauthentication|permitrootlogin|pubkeyauthentication) "'
bash "$VPS_SH" connect <alias> 'ufw status verbose; nft list tables 2>/dev/null; systemctl is-enabled nftables 2>/dev/null || true; cat /etc/resolv.conf; timedatectl; swapon --show; free -m'
```

回报必须写清：

- 系统版本与内核；别名、IP、端口、登录方式（仅密钥）
- 基础工具安装结果（本地依赖是否齐全；远端是否无 `missing:` 输出）
- `sshd -T` 实际生效值（含 `permitrootlogin` 原值照实写）；密码登录被拒的实测结果
- UFW 是否开启、放行了哪些端口；`nft list tables` 是否只剩 UFW 的表、`nftables.service` 是否 masked/disabled（或说明为何保留 nftables 并已同步放行）
- DNS 写入内容与解析验证；IPv6 开关/地址优先状态（没改也写明没动）
- 时区与同步状态、Swap 大小与 swappiness
- BBR 是否开启及 `check` 结果；initcwnd 32 是否生效：`initcwnd-tune.sh check` 返回 0、v4/v6 默认路由带 `initcwnd 32 initrwnd 32`、`initcwnd-tune.service` enabled
- 未做/待用户确认项（云安全组、80/443、后续业务部署等）


## 老机补齐注意事项（实测）

- 先只读预检，已生效的步骤直接跳过：SSH 端口/密钥、防火墙、时区、swap 通常已达标，不要为了「按流程」重做（老机可能还跑着 iptables + fail2ban，硬开 UFW 有断网风险）。
- `/etc/nsswitch.conf` 的 hosts 行含 `resolve` 且 systemd-resolved 在跑时，只按 DNS 一节写 `/etc/resolv.conf` 不会改变解析路径（glibc 走 nss-resolve）；要同步把 `/etc/systemd/resolved.conf` 的 `DNS=` 改成同一组上游并关 `DNSOverTLS`，或去掉 `resolve` 改用 `dns`。
- 老机器常见旧调优残留：`net-tune-persist` / `bbr-optimize-persist` / `dns-purify-persist` / `initcwnd` / `cpa-sk5-whitelist` / `net-tcp-boot-watch(.timer)` 与 `zzz-bbr-ultimate.conf` / `zzz-local.conf` / `zzz-reserved-ports.conf` / `99-tfo.conf`。先 tar 备份再删；删完 `bbr-tune.sh apply`，`/etc/sysctl.d/` 只留 `zzz-vps-net.conf`。
- 旧 `.bashrc` 可能仍 source 已删除的 `~/.acme.sh/acme.sh.env`，每次 ssh 都报错；删掉该行。
- **GCP 实例自定义 hostname 会被覆盖**：`hostnamectl set-hostname` 之外还要停用/覆盖 `/etc/dhcp/dhclient-exit-hooks.d/google_set_hostname` 与 `/usr/lib/networkd-dispatcher/{configured.d,routable.d}/google_hostname.sh`（可在 `/etc/networkd-dispatcher/...` 放同名 no-op 脚本覆盖），同步整理 `/etc/hosts`，最后重启验证；否则重启后会被 metadata hostname 改回 `instance-...`。
- **apt purge 不要用 `linux-image-6.1*` 这类通配符**：apt 会把 `6.1*` 匹配到 `6.12.x`，可能误删备用/正在运行的内核。清理旧内核时按 `dpkg -l 'linux-image*'` 列出完整包名后精确点名 purge。

## 严禁事项

- 不清盘重装系统、不换内核：清盘不可恢复，换内核可能开不了机且没有现场救援。
- 云安全组没放行新端口就执行 `port`；没先放行 SSH 端口就 `ufw --force enable`：会立刻 SSH 失联，只能去商家面板救。
- 改 `authorized_keys`、sshd 配置或端口后，用复用连接（ControlMaster）当复验依据：复用连接会跳过重新认证，给出假阳性。
- 把密码、私钥内容写进命令行参数、日志或聊天正文：会留在进程列表、shell 历史和会话记录里造成泄露。
- 跳过只读预检直接改配置；跳过用户确认直接改端口、关闭 IPv6 或开 UFW：可能改错机器或断掉正在使用的连接。
