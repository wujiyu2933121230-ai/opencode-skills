# 主机报错巡检：命令与噪声判读

> 目标是“SSH 根本登不上 / 只有 IPv4 或 IPv6 一侧不通”时，先走 `references/unreachable-host-triage.md`；本文件针对的是能登上机器之后的报错巡检。

## 0. 常规状态快照（用户问「看一下 X 现在的状态」）

一次采集跑 `scripts/host-status-snapshot.sh`（只读，可上生产机）：

```bash
ssh -F ~/.ssh/vps.config -i ~/.ssh/vps -o ControlMaster=no -o ControlPath=none <alias> \
  'bash -s -- <域名1> <域名2>' < ~/.hermes/skills/ssh-vps-manage/scripts/host-status-snapshot.sh
```

采集顺序：在线（`ssh-vps.sh status`）→ 负载/内存/磁盘 → failed units + 关键单元状态 → 容器（含 health）→ 监听端口（分清回环与对外）→ 高内存进程 → fail2ban → 站点证书到期。**对外可达性不包含在内，必须另测**（本机 `curl --resolve <域名>:443:<公网IP>` + TCP 握手，或从另一台机器探），`ss` 里有 `0.0.0.0` 不等于外网能进。少这一步就是把「本机进程都在跑」当成「服务对外正常」。

报告口径（用户要的形状）：一张规格/资源表 → 分块短结论（容器与站点、暴露面、安全）→ 最后只列 1–2 个真正值得动的「小项」并问一句是否处理。不写排查过程，不贴环境日志原文；同一类噪声（残留 failed 单元、agent 断线重连）合并成一句带频次的话。

| 现象 | 判读 |
|---|---|
| `curl -k https://127.0.0.1/` 报 `tlsv1 alert internal error` | 不是服务挂了：只配命名站点（无 default/fallback site）的 Caddy 在没有 SNI 时必然握手失败。本地探活一律带 SNI：`curl --resolve <域名>:443:127.0.0.1 https://<域名>/` 或 `openssl s_client -connect 127.0.0.1:443 -servername <域名>` |
| `lscpu` 显示 `Intel Core Processor (Broadwell, IBRS)`、`Socket(s): 2 / Core(s) per socket: 1` | KVM 下这是 QEMU 上报的兼容 CPU model 与拓扑呈现，**不是宿主真实 CPU，也不代表物理双路**。报规格时必须点明这一层；反之 6 socket × 1 core 就是 6 个 vCPU，别读成 6 路物理机 |
| `fail2ban-client status` 空输出且 rc=0（经 `ssh-vps.sh <alias> "…"` / heredoc 包装） | 先在直连 ssh 上复跑一次再下结论；直连正常则问题在包装层，不是 fail2ban 没 jail |
| `systemctl --failed` 里 `not-found failed`（如已卸载的 `exim4.service`） | 残留记录，非故障：`systemctl reset-failed <unit>` 清告警，报告里归入「小项」 |
| `du -sh A B C` 一次传多个路径，逐目录数字相加远大于总占用 | 不是算错：`du` 在同一次调用里按 inode 去重，pnpm store 与 `node_modules` 之间的交叉硬链接只算一份 | 报体量每个目录单独跑一次 `du -sh`，总量再单跑一次；两者不等时以单参数总量为准，报告里不写「明细相加」 |
| `df` 已用与 `du -xhd1 /` 各目录相加差出一大块（如 6.5G vs 3.7G） | 差的是文件型 swap：`/swapfile` 就在 `/` 下，但 `du -d1` 只列目录、不出同层单文件行 | 先 `ls -lh /swapfile; swapon --show` 对上差额再谈别的；报磁盘账时把 swapfile 单列一行，别当成「找不到的占用」去翻日志/镜像 |
| `journalctl --vacuum-size=50M` 之后 `--disk-usage` 仍显示 57M | 活动 journal 文件不参与裁剪，vacuum 只裁归档段 | 报数用 `--disk-usage` 的实测值，不写「没压到目标值」也不反复重跑 |
| `/var/run/reboot-required` 存在，但 `apt list --upgradable` 为 0 | **不能据此判为过期标记**：`/run` 是 tmpfs，该文件必是本次 uptime 内某次安装/升级写下的，可能对应一次真待重启（内核/中间件换了但还跑旧版本） | 删之前先比 `uname -r` 与 `ls -1 /boot/vmlinuz-*`、`ls /lib/modules` 的最新版本；两者不同就是真待重启，先告诉用户并问何时重启，只有内核一致且 marker 明显来自已回滚的操作才可 `rm` |
| `pgrep -af <名字>` 经 ssh 执行永远有输出 | 远端 `bash -c` 的 cmdline 本身就含这个名字，命中的是自己 | 用 `pgrep -x <名字>`（`comm` 才是真进程名）+ `ss -ltnp \| grep :<端口>`；两者都空才能说「进程已消失」 |
| monitor/探针 agent 日志反复 `Connection reset without closing handshake` 后 2 秒内重连 | 对端（Cloudflare 侧）重置，属噪声；按 24h 重连次数给一句结论即可，别当故障排 |

## 1. 一次性采集（本机直接跑；远端用 ssh-vps-run.sh 发送）
```bash
uptime; free -h; df -hT -x tmpfs -x devtmpfs -x overlay; df -i / | tail -1
systemctl --failed --no-pager
docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
docker ps -a --filter health=unhealthy --filter status=restarting --filter status=exited --format '{{.Names}} {{.Status}}'
journalctl -p 3 --since "24 hours ago" --no-pager -q | tail -60
dmesg --level=err,crit,alert,emerg -T | tail -30
journalctl -k --since "7 days ago" --no-pager -q | grep -iE "oom|killed process" | tail
# 按标识符统计 warning 来源，快速看是谁在刷屏
journalctl -p 4 --since "24 hours ago" --no-pager -q -o json | python3 -c "import sys,json,collections;print(collections.Counter(json.loads(l).get('SYSLOG_IDENTIFIER','?') for l in sys.stdin).most_common(15))"
# 容器日志 error 计数（再对高的单独聚合）
for c in $(docker ps --format '{{.Names}}'); do echo "$c $(docker logs --since 24h $c 2>&1 | grep -ciE 'error|exception|fatal|panic')"; done
# 附带：待装安全更新、时间同步、重启需求
apt list --upgradable 2>/dev/null | grep -v Listing; timedatectl | grep -E 'synchronized|NTP'; ls /var/run/reboot-required 2>/dev/null
```
再对刷屏的一类做聚合：`grep -oE 'by [0-9.]+' | sort | uniq -c`（按来源 IP）、对 nginx error 去掉 client/request 后 `sort | uniq -c`（按路径）。

## 2. 噪声 vs 真问题判读表
| 现象 | 判定 | 依据/处理 |
|---|---|---|
| sshd `kex_exchange_identification: Connection closed by remote host`，固定间隔（~30s）、来源单一 | 噪声：客户端/监控 App 的端口存活探测（只建 TCP 不握手） | 查来源 IP 是否曾 `Accepted publickey`（=用户自己的出口或自有 VPS）；随机多 IP + `Invalid user` 才是爆破 |
| OpenResty/nginx `open() ... failed (2: No such file)` 大量、路径为 login.jsp/.well-known/version 等 | 噪声：公网扫描器打默认站点 | 按路径聚合即可确认 |
| 1Panel `[AppStore] download icon failed status=429` | 噪声：官方源限流 | 只影响图标 |
| `networking.service` failed，但 `ip -br addr` 地址/网关齐全 | 状态残留，非故障 | 多因重启服务时 `ifup` 重复加地址失败；`systemctl reset-failed networking`，勿在远端重启网络 |
| `systemctl --failed` 唯一命中 `rc-local.service`，日志 `Control process exited, code=exited, status=203/EXEC` | 噪声：`/etc/rc.local` 没有 shebang 或不可执行（云镜像常留个只有 `exit 0` 的空壳） | 先 `cat /etc/rc.local` 确认是空壳，再 `systemctl disable rc-local && systemctl reset-failed rc-local`；**不要**给空脚本补 shebang，那只会让它每次开机“成功地失败”一次。台账里“failed units”归零后汇报要说明是误报，不是修好了某个服务 |
| fail2ban running 但 0 failed/0 banned 且 `File list: /var/log/auth.log`（空文件、rsyslog inactive） | 配置失效 | 改 `backend = systemd`，见 `references/security-audit.md` fail2ban 段 |
| 应用容器日志里同一上游反复 403 / 额度错误 | 需留意：该上游渠道的 key 或额度受限 | 报出渠道名（`docker logs <container>` 里的上游配置段），不必深挖 |

## 3. 溯源技巧
- **短连接找发起进程**：对端是自有 VPS 时，在对端循环采样抓瞬时连接：
  `for i in $(seq 1 450); do ss -tnp "( dport = :${SSH_PORT:-22} )" | grep <本机IP>; sleep 0.08; done | sort -u`
  `users:((...))` 字段直接给出进程名/PID；`TIME-WAIT` 只能证明有连接，不带进程。代理类 agent（如 自建 agent）出现在这里时，它只是转发了别人的流量，不是真正发起方。
- 来源 IP 突然切换时，对比切换时刻前后的 `Accepted` 记录——同一时段用户从新出口登录，说明是同一客户端换了线路（如切到代理节点）。
- unit 失败时间早于 journal 保留期时，`journalctl -u` 可能为空；看 `/run/network/ifstate*` 等运行态文件和 `systemctl status` 里的 ExecStart 退出码推断，并在报告里注明"原因未核实"。
