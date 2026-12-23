---
name: ssh-vps-manage
description: "Manage VPS servers over SSH: initialize a fresh VPS (per-host key, lock password login, SSH port switch, UFW firewall, DNS/IPv6, timezone, swap, optional BBR/initcwnd tuning, htb rate limiting), plus health checks, Caddy/TLS, Docker, apt upgrades, disk cleanup. Use when asked to provision, harden, retune, inspect, or clean up the user's own VPS. Not for writing SSH scripts/blog posts, Ansible playbooks, tc/netem scripts, packet-loss/latency tests, Nginx proxies, or VPS shopping advice. 触发词：VPS、初始化、新机开荒、开荒、新服务器配置、provision/bootstrap、服务器、SSH、远程登录、跳板机、密钥、改端口、SSH 加固、巡检、BBR、initcwnd、限速、htb、带宽、口速、流量整形、网络调优、防火墙、UFW、放行端口、DNS、IPv6、Swap、Caddy、Caddy 反向代理、证书、Docker、清理磁盘、系统更新。Use whenever these come up."
license: MIT
compatibility: "Requires bash, ssh, ssh-keygen (OpenSSH) and a working python3 or python locally (used for SSH config editing; Windows app-store stub does not count); expect for password-based key deployment (not bundled with Git Bash — use WSL or append the public key manually). Remote hosts: Debian 13 (Ubuntu 22.04+ works too) with systemd. Works on Linux, macOS, and Windows via Git Bash or WSL. The init installs base tools (git, python3, ufw…); Caddy/Docker optional, installed separately."
metadata:
  author: ssh-vps-manage contributors
  version: "1.3.4"
  hermes:
    tags: [ssh, vps, devops, server, security, bbr, ufw, dns, caddy, docker, tc, htb, initcwnd]
---
# SSH VPS Manage

通过本地 `~/.ssh/vps.config`（由 `~/.ssh/config` 自动 `Include`）统一管理多台 VPS 的接入、SSH 加固、并发巡检与日常运维，固定 `IdentityAgent /dev/null` 隔离外部 ssh-agent。

**密钥与端口约定**
- **每台独立密钥**：新别名由 `add` 自动生成独立 ed25519 密钥 `~/.ssh/vps-keys/<alias>`，该别名块的 `IdentityFile` 指向它；不要让多台机器共用同一把新密钥。已有别名如果已有旧共享密钥（默认 `~/.ssh/vps`，可以用 `VPS_KEY_PATH` 改），会继续兼容使用，建议逐台轮换到独立密钥。
- **端口不固定**：每台端口记录在 `vps.config` 的 `Port` 字段。`port <alias>` 省略新端口时会在 **20000–29999** 中随机生成（避开 Linux 临时端口池 32768–60999、K8s NodePort 30000–32767 段，以及 20000/2222/2375/2376/2379/2380/25565/27017 这几个常见服务端口），不通会自动回滚。用户指定 2222 等常见被扫端口时，先提醒其属于常见端口、建议用随机高端口并确认是否坚持，再执行。
- 新别名 `add` 不带密码时只生成密钥不下发；需要用 `sync-key --password-stdin` 下发，或手动把 `~/.ssh/vps-keys/<alias>.pub` 追加到目标机。同一台机器的多个别名各自有独立密钥，不会互相继承登录权限。

## 子模块参考

以下内容在本 skill 的 `references/` 下，按需加载；配套脚本在 `scripts/`。

| 场景 | 参考文档 | 配套脚本 |
| --- | --- | --- |
| SSH 接入、密钥、端口、lock、同步/巡检、深度排障 | 本文件 + 下方专题参考 | `scripts/ssh-vps.sh` |
| **全新 VPS 初始化全流程**（本地依赖→接入→预检→远端基础工具→lock→port→UFW→DNS→时间→Swap→BBR→initcwnd 32→验收） | `references/vps-initialization.md` | 各步骤配套脚本/参考 |
| BBR 调优（status / apply / check / revert） | `references/bbr-tuning.md` | `scripts/bbr-tune.sh` |
| 默认路由 initcwnd 32（默认装，带开机 unit；验收 `initcwnd-tune.sh check` 返回 0、v4/v6 默认路由带 `initcwnd 32 initrwnd 32`、`initcwnd-tune.service` enabled；不改 qdisc/sysctl，不与 BBR/htb 冲突） | `references/vps-initialization.md` 10b | `scripts/initcwnd-tune.sh` |
| 整机 htb 限速（可选，只建议优化线路） | `references/net-shaping.md` | `scripts/net-limit.sh` |
| UFW 防火墙规则 | `references/ufw-firewall.md` | — |
| 混合 DNS、IPv6 开关、IPv4/IPv6 优先 | `references/vps-dns-ipv6.md` | — |
| 时间同步、Swap、swappiness | `references/vps-time-swap.md` | — |
| Caddy 建站 / 反代 / 证书 | `references/caddy-management.md` | — |
| Docker 管理、排查与装前预检 | `references/docker-management.md` | `scripts/image-facts.py` |

## 收尾验收速查（回答/报告必须写全）

- **initcwnd 32**：`bash initcwnd-tune.sh check` 返回 0；`ip -4 route show default`（有 IPv6 再 `ip -6 route show default`）看到 `initcwnd 32 initrwnd 32`；`systemctl is-enabled initcwnd-tune.service` 为 `enabled`。
- **`lock` 后 PermitRootLogin**：脚本不改它，`sshd -T` 里可能仍是 `yes`；只要 `passwordauthentication no`、键盘交互认证关闭、全新连接用密码被拒即为成功，报告照实写「PermitRootLogin 仍为 yes，但密码认证已关闭」。
- **`net-limit.sh` 持久化与 remove**：持久化靠 `/var/lib/net-limit/state` + `net-limit.service`；`remove` 恢复 root `fq` 并清理 ingress/ifb；无 state（或 root 已不是本脚本 `htb 1:`）时拒绝拆除，不会误删别人的队列（`--force --iface <网卡>` 才强制）。

## 命令速查

**路径约定**：`$SKILL_DIR` 指本 skill 的实际安装目录（任意路径均可）；下面命令与各 references 里的 `$SKILL_DIR` 都指同一目录。

```bash
export SKILL_DIR="/path/to/ssh-vps-manage"   # 改成实际安装目录
export VPS_SH="$SKILL_DIR/scripts/ssh-vps.sh"
```
结果以 `OK:`/`Done:` 或 `FAIL:`/`ERROR:` + 非零退出码判定：

```bash
bash "$VPS_SH" init-key                                              # 可选：生成兼容旧机的默认密钥 ~/.ssh/vps（已存在不覆盖）
bash "$VPS_SH" list                                                  # 列出受管别名、IP、用户、端口
bash "$VPS_SH" add <alias> <host> --user root --port 22 [--jump <j>] # 登记/更新别名（新别名自动生成 ~/.ssh/vps-keys/<alias> 独立密钥）
printf '%s\n' "$PW" | bash "$VPS_SH" add <alias> <host> --port 22 --password-stdin   # 登记并用该机专属密钥同步 + 探针验证
printf '%s\n' "$PW" | bash "$VPS_SH" sync-key <alias> --password-stdin               # 单独下发该别名公钥并验证真实登录
bash "$VPS_SH" status [alias|--all]                                  # 单机或并发无复用探测在线状态
bash "$VPS_SH" info <alias>                                          # 采集系统/内核/CPU/内存/磁盘/IP/Uptime
bash "$VPS_SH" connect <alias> "uname -a"                            # 执行命令（亦可简写 bash "$VPS_SH" <alias>）
bash "$VPS_SH" lock <alias>                                          # 关闭密码认证（含回滚看门狗与全新连接复验）
bash "$VPS_SH" port <alias> [newport]                                # 平滑切换 SSH 端口（省略则随机 20000–29999，不通自动回滚）
bash "$VPS_SH" pull <alias> <remote_path> [local_path]               # 拉取文件至本地暂存（保留初始 .bak）
bash "$VPS_SH" push <alias> <local_path> <remote_path> --check '<cmd>' # 远端备份后覆盖并校验，失败自动恢复
bash "$VPS_SH" migrate                                               # 迁移旧全局 Host * 复用为每别名独立块
bash "$VPS_SH" rm <alias>                                            # 仅从本地 vps.config 移除别名（不动远端机器）
```

- **改远端复杂配置走 pull → 本地 patch → `push --check`**（严禁远端 `sed` 拼接或无校验整文件覆写）：`--check` 示例——nginx `nginx -t`（容器内 `docker exec openresty openresty -t`）、xray `xray run -test -config /etc/xray/config.json`、compose `docker compose -f <file> config >/dev/null`、sshd `sshd -t`。`pull` 首次生成 `<local_path>.bak` 且后续不覆盖；`push` 覆盖前在远端留 `.bak.<时间戳>`，`--check` 非零或传输中断立即用备份恢复（新建文件则删除）。
- **多行远端脚本**：复杂命令避免单行嵌套引号，改用 `scripts/ssh-vps-run.sh <alias> <<'REMOTE' ... REMOTE`（交互终端带命令时自动加 `-t`）。
- **远端盘点先 `ls` 再 `cat`**：不要直接对目录或通配符 `cat`，可能把 ELF 二进制灌进上下文；先分辨文本配置（`.env`/`.json`/`.yaml`/`.service`）再点名读取。
- **`REMOTE` heredoc 内不要再嵌套第二层 heredoc**：会静默截断；多步部署脚本先本地 `write_file` 落盘后 `bash -s` 直灌执行，并核对目标别名的 `Host` 全称。
- **`bash -s` 只接受脚本，不接受数据文件**：传配置/公钥等内容走 base64 编码落到临时文件再原子替换，替换前备份并回读 `sha256sum` 对拍。
- **凭据不要通过命令回显/聊天正文传递**：跨机取文件用 `pull` 成文件后校验，写 `.env` 时避免在带格式化符的命令里拼接密钥，写完检查语法。
- **`ssh` 的目标主机之后的一切都是远端命令**：`-i`/`-o`/`-p`/`-F` 必须写在目标主机之前；多步远端操作优先落盘后执行。
- **复用连接会掩盖认证失败**：改 `authorized_keys`、`sshd_config` 或端口后，验活一律用 `-o ControlMaster=no -o ControlPath=none`（或脚本内置 `probe_login`）。

## 新机 / 旧机接入流程

### A. 已有密钥直接接入（对端已写入公钥）

1. 首次连接建议 `StrictHostKeyChecking=accept-new` 写入新主机指纹（之后指纹突变会拒绝连接）：
   ```bash
   ssh -F ~/.ssh/vps.config -i ~/.ssh/vps-keys/<alias> -p <port> -o StrictHostKeyChecking=accept-new root@<ip> "hostname"
   ```
2. 注册别名并验证：`bash "$VPS_SH" add <alias> <ip> --port <port> --user root && bash "$VPS_SH" status <alias>`。

### B. 全新机器接入（用初始密码下发公钥）

1. 不需要先 `init-key`：`add` 对全新别名会自动生成 `~/.ssh/vps-keys/<alias>` 独立密钥并写入 `vps.config`。
2. 通过 `VPS_SSH_PASSWORD` 或 `--password-stdin` 执行 `add <alias> <ip> --port <port>`（自动用新密钥下发公钥并做无复用探针验证）。
3. 确认 `status <alias>` 返回 `online` 后，按需执行 `lock <alias>` 和 `port <alias>`；从本地依赖检查、接入、只读预检、远端基础工具安装到加固、端口、UFW、DNS、时间、Swap、BBR、initcwnd 32 的完整固定顺序与验收见 `references/vps-initialization.md`。

- **别名约束**：仅允许 ASCII 字母、数字、`.`、`_`、`-`；非 ASCII 主机名映射为等价 ASCII 别名。

## 换 IP / 整机替换收尾

1. 新 IP 先用该别名密钥直登并看 `uptime`；若 uptime 断了说明已重装，重新做一遍 SSH 加固（`lock` 关密码、换端口、下发新密钥）再继续。
2. 本地别名用 `bash "$VPS_SH" add <alias> <新IP> --user root --port <该别名端口>` 原地更新。`~/.ssh/vps.config` 含敏感配置，不要手工用文本编辑器批量改，统一走 `add`。
3. DNS 记录逐条核对：改指向前备份快照，改后用多个公共解析器（`1.1.1.1`、`8.8.8.8`）复验。
4. 若机器上跑着外部面板/监控 agent：检查其登记的主地址与 pull 地址是否同步更新；走域名的出向连接通常无需改。
5. 远端用 `grep -rn '<旧IP>' /etc /opt 2>/dev/null` 复核残留引用；需要恢复服务时按原部署方式重建并验收。
6. 更新资产台账（IP、端口、服务清单），历史记录不要篡改旧值。

## `lock` / `port` 安全契约

- **先验后改**：两项都会修改远端 `sshd`，脚本强制先跑无复用 `probe_login`，密钥不通立即终止。
- **`lock` 不改 `PermitRootLogin`**：只关 `PasswordAuthentication` / `KbdInteractiveAuthentication` / `ChallengeResponseAuthentication` 并保持 `PubkeyAuthentication yes`。商家镜像常见 `permitrootlogin yes`，这不算失败：密码/键盘交互认证已全关，root 只能走密钥；验收看 `passwordauthentication no`，`permitrootlogin` 原值照实记录。
- **远端超时自动回滚**：改配置前备份 `/etc/ssh/sshd_config` 与 `sshd_config.d/`，并挂载限时看门狗（默认 180s，`systemd-run --unit=sshvps-rollback`）；`sshd -t` 预检失败当场还原不重启；重启后必须从本地发起全新无复用登录复验通过，且远端回传 `DISARMED` 确认 `/run/<unit>.armed` 已清除才算完成。解除看门狗失败时脚本会报错退出并拒绝更新本地配置，防止 180s 后远端回滚造成本地与远端端口失步。
- **改端口前先确认云厂商安全组/外部防火墙已放行新端口**：脚本按“新旧端口并存 → 实测新端口 → 移除旧端口 → 二次复验”执行，失败自动回滚旧端口；支持自动尝试放行 `ufw`/`firewalld`，并在切换成功后清理 UFW 旧端口规则。存在原生 `nftables` input drop 链时，`port` 会先预检新端口是否被允许，未放行则提前中止不改 sshd（需手动更新 nft 配置或按 `references/ufw-firewall.md` 统一到 UFW）。
- **商家 NAT 端口映射机器**：外部登录端口与远端 `sshd` 实际监听端口不一致（`info` 可能显示 CGNAT 100.64.x）时，内部端口改动可能让原映射失效。**无公网 IPv6** → 只做 `lock`，内部端口不动；**有公网 IPv6** → 可直接登记 v6 直连并使用随机高端口（双端口并存 → 从 v6 直连新端口复验 → 收单端口），商家 NAT 通道保留为救援口。
- **Ubuntu 22.10+ / 24.04 `ssh.socket`**：若启用了 socket activation，`ssh.socket` 可能忽略 `sshd_config.d` 的端口配置；需先 `systemctl disable --now ssh.socket && systemctl enable --now ssh.service`。
- **`sshd_config.d` 优先级陷阱**：`sshd_config` 顶部 `Include .../sshd_config.d/*.conf`，同一关键字只取最先读到的值。锁密码要直接改写已经在设该关键字的 drop-in（或新建字典序更靠前的文件；仅在后面加新文件无效），并用 `sshd -T` 复核，再用 `PreferredAuthentications=password -o PubkeyAuthentication=no` 实测拿到 `Permission denied (publickey)`。
- **脚本不可用时的等价手工路径**：先用 `sshpass -e` 等方式下发公钥并独立验证密钥登录，再分两段手工改端口：并存新端口 + `sshd -t` + 挂看门狗 + 重启 + 本地新端口复验；然后收成单端口并关密码，复验“新端口密钥可登、旧端口关闭、密码被拒”，最后解除看门狗。漏解除看门狗会在超时后静默回滚成密码登录。
- **`ss -ltn | grep sshd` 永远为空**：不带 `-p` 时 `ss` 不显示进程名；核端口用 `ss -ltnp | grep sshd`。
- **IPv6-only 机器**：`add <alias> <裸IPv6> --port <port>` 会把 IPv6 写进 `HostName`，OpenSSH 可以直接解析，不需要方括号或额外 `AddressFamily`。

## 并发执行与连接复用规则

- **多机并发**：同时操作多台 VPS 时并行发起独立调用，不要在一个命令末尾拼 `&` 后台符。
- **按别名作用域复用**：`add`/`migrate` 只在各 `# SSH_VPS_MANAGE` 别名块内写 `ControlMaster auto`、`ControlPath ~/.ssh/sockets/%r@%h:%p`、`ControlPersist 10m`（更新别名/改端口时保留 `ProxyJump` 等自定义指令）；不要在 `vps.config` 顶层写 `Host *`，否则会污染 `github.com` 等外部 SSH 连接。
- **`ControlMaster` 复用假阳性**：长连接存活期间（默认 10 分钟）会跳过重新认证；修改 `authorized_keys`、`sshd_config`、端口后验证登录必须用脚本探针或显式加 `-o ControlMaster=no -o ControlPath=none`。
- **macOS vs Linux 配置兼容**：脚本仅在 Darwin 下自动写入 `UseKeychain yes`；Linux 下写该指令会导致 `Bad configuration option: usekeychain`。
- **`Include` 必须放在 `~/.ssh/config` 顶部**：若写在某个 `Host` 块之后，`vps.config` 里的别名会被吞进那个 Host 上下文而失效。改完用 `ssh -G <alias> | grep -E '^(hostname|port)'` 复核。
- **跨机对比日志时间前先取每台时区**：不同 VPS 可能分别使用 UTC、UTC-8、Asia/Shanghai；先 `timedatectl show -p Timezone --value` 再换算，不能直接比较日志里的时分秒。
- **远端 `du`/`pgrep` 陷阱**：多个路径一次 `du -sh` 会按 inode 去重，逐目录相加可能不等于总量；`pgrep -af <名字>` 会命中经 ssh 执行时自身的 `bash -c` cmdline，判进程消失用 `pgrep -x <comm>` 配合 `ss -ltnp | grep :<port>`。

## 专题参考（`references/`）

- 全新 VPS 初始化全流程（本地依赖 → add → 只读预检 → 远端基础工具 → lock → port → UFW → DNS → 时间 → Swap → BBR → initcwnd 32 → 总验收） → `references/vps-initialization.md`
- 批量无交互 `apt-get upgrade`、自动安全更新、磁盘清理与 `.sql` 备份归档 → `references/maintenance.md`
- 跳板机 / ProxyJump / `ProxyCommand` 与“跳板配了但连不上”的三层排查 → `references/jump-host.md`
- 客户端私钥体检与修复（权限、尾部换行/CRLF/编码、指纹反查、滞留连接清理） → `references/client-key-repair.md`；脚本 `scripts/keyfile-doctor.sh`
- 主机报错只读诊断（负载/OOM/failed unit/journal 聚合）、状态快照 → `references/host-health-check.md`；脚本 `scripts/host-status-snapshot.sh`
- 时钟同步故障（`timedatectl`/`chronyc`、UDP 123 被封锁、NTS over TCP 4460） → `references/clock-sync.md`
- 单点 HTTPS 延迟与边缘节点判定 → `references/endpoint-latency.md`
- 机器级限速 htb + fq（**只建议优化线路，可选、不进默认初始化**）、root qdisc 所有权与开机恢复冲突 → `references/net-shaping.md`；配套 `scripts/net-limit.sh`，口速实测 `scripts/portspeed.sh`
- 对外暴露面实测与云安全组/容器端口三层取证 → `references/exposure-audit.md`

## 安全加固验收底线

- 报“已加固”前必须用 `-o ControlMaster=no -o ControlPath=none` 建全新连接复核，并实测密码登录被拒。
- 报“哪些端口对公网开放”只认外部实测（从另一台机器发起 TCP 握手，并同时测一个已知开放端口做对照）；`ss` / `docker ps` 里的 `0.0.0.0` 不代表外网可达，云安全组/外部防火墙需单独确认。
- `v6-only` / CGNAT 机器的公网暴露面以公网 IPv6 为准，v4 映射端口只是入口之一；IPv4 与 IPv6 暴露面分开报告。
- 验证隧道/代理是否生效时，对照测试要在被测客户端退出后再跑，确保两个出口 IP 确实不同。

## 验证与回归测试

- 结构与 frontmatter 校验（frontmatter、description ≤1024 且目标 ≤700、compatibility ≤500、引用文件存在、每份 reference 有 `## When to Use`）：`python3 $SKILL_DIR/scripts/validate-skill.py`
- 离线安全回归（不触碰真实机器）：`bash $SKILL_DIR/scripts/verify-skill.sh`（显式传 `<test-alias>` 才跑在线项；含 per-host key 与随机端口范围断言，以及 net-limit/initcwnd 的 stub tc/ip 功能测试）。
- 容器沙盒全链路测试（`add --password-stdin`、per-host key、`lock`/`port`/回滚/复用假阳性/`push` 回滚/ProxyJump）：`bash $SKILL_DIR/scripts/verify-skill.sh --docker`（约 40s；等价直跑 `scripts/test-in-docker.sh`）。
- 改密钥/端口/连接逻辑后两者都跑；Docker E2E 中新别名不继承已有密钥，测试需预装各自的 `~/.ssh/vps-keys/<alias>.pub` 或走 `--password-stdin`。

## 运行依赖

- `ssh`、`ssh-keygen`（OpenSSH）
- `python3`（或 `python`）：读写 `vps.config` 的配置引擎；启动时会实跑 `-c 'print(1)'` 探测，Windows 应用商店占位 stub 会被跳过。无可用 Python 时仅随机端口退回纯 bash `$RANDOM`，其余配置命令报错退出
- `expect`：`sync-key --password-stdin` / `add --password-stdin` 密码下发公钥的唯一依赖（Git Bash 默认没有 expect，Windows 上需 WSL 或手工把 `~/.ssh/vps-keys/<alias>.pub` 追加到目标机）；`sshpass` 可选，仅 `sshpass -e` 手工兜底路径会用到
- 本地可选：`curl`（端口测速/延迟专题使用）
- 远端：`systemd-run`（看门狗）、`sshd`；防火墙用 `ufw`；时间同步需 `systemd-timesyncd` 或 `chrony`；Caddy/Docker 安装需要 `ca-certificates`、`curl`、`gnupg`（初始化流程步骤 3 统一安装）
- 安装示例：Debian/Ubuntu `apt install -y python3 expect`（sshpass 可选，无需 `python-is-python3`）；macOS `brew install expect`
