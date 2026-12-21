# 内核网络参数：要不要动、动哪几条

## When to Use

用户问某台机器的内核网络参数（BBR/fq/sysctl 缓冲区）要不要调、某份 VPS 调优脚本的参数值不值得照抄、或「只开 bbr+fq 够不够」；也用于反查一份已经在跑的调优配置到底是收益还是装饰。

> 2026-12-21 口径更新：当前统一落地以本 skill 的 `references/bbr-tuning.md` + `scripts/bbr-tune.sh` 为准——固定 16MB 缓冲上限、写 `/etc/sysctl.d/zzz-vps-net.conf`、逐键回读、失败自动回滚。旧的 `fleet-net-tune.sh` 批量方案已废弃，不再使用；本文件保留用于理解机制和验收。

## 1. 先用实测决定有没有调优空间

调优脚本里的绝对值（当前标准是 16MB 缓冲上限；旧方案有 64MB、`tcp_mem` 取 1/4 等）只在 BDP 与丢包足够大时才有意义。动手前在本机取四个数：

```bash
nproc; free -m | awk 'NR==2{print "mem="$2"MB"}'
getent hosts <真实上游域名>            # 先解析，再 ping 解析结果，别 ping 域名就下结论
ping -c3 -W2 -q <ip>                  # 每个真实上游各测一次，不要只测 1.1.1.1
curl -o /dev/null -s --max-time 10 -w '%{speed_download} %{time_starttransfer}\n' \
  'https://speed.cloudflare.com/__down?bytes=30000000'   # 跑两次，取稳的那个
nstat -az | grep -E 'TcpOutSegs|TcpRetransSegs|TCPLostRetransmit|TCPTimeWaitOverflow|TCPMemoryPressures|TCPAbortOnMemory|ListenOverflows'
dmesg -T | grep -iE 'time wait bucket|orphan|conntrack'
```

判读：

- BDP = 吞吐 × RTT。socket 缓冲区上限只在 BDP > 默认 4MB 时才咬人，约等于「≥1Gbps 且 ≥33ms」。RTT 0.3–30ms、单流已跑满 Gbps 的机器，加大缓冲（16MB 或 64MB）的收益是零。
- 缓冲区上限是 cap 不是预分配：设大既无害也无用。要讲风险就讲它对单连接内存失控面的放宽，别讲成「吃内存」。
- `TCPMemoryPressures` / `TCPAbortOnMemory` 长期为 0 → 全局 TCP 内存上限从未触发，调 `tcp_mem` 无收益。
- 重传率 `TcpRetransSegs / TcpOutSegs` 低于 0.1% 时路径本身干净，所有拥塞控制参数调整都落在噪声里。
- `TimeWaitOverflow` / `ListenOverflows` 为 0 才敢说端口范围与 backlog 不需要动。
- `ethtool <dev> | grep Speed` 在 virtio 上返回 `-1`，拿不到口速；口速只能实测：单流一次 + `printf '%s\n' 1 2 3 4 | xargs -P4 -I{} curl -s -o /dev/null --max-time 25 -w '%{speed_download}\n' "<测速端点>&i={}"`。单流答「单连接能跑多少」，并发答「口有多大」，两个数分开报；**各流的 speed_download 是各自平均期内的速率，不能相加当总带宽**（单流 157MB/s、四流 203/101/68/51 合计 425MB/s 就是这种假加总）。terminal 工具拒绝 `&` 后台符，并发一律走 `xargs -P`。
- **探测点太近会把「口速」当成「线路能力」**：到 1.1.1.1 / speed.cloudflare.com 的 RTT 只有 0.7–0.8ms 说明同 IX 直连，此时测出 1.2–3Gbps 只证明网卡上限；脚本「智能检测」报 10000 Mbps 这类封顶值多是这个原因。决定用户体验的是跨境 RTT 150–250ms 那一段的实际单流吞吐，按那段算 BDP 才有意义。

## 2. 只保留有机制的项

默认 bbr+fq 已经拿走绝大部分收益。逐项判：

- `net.ipv4.tcp_notsent_lowat=16384` → 回 `4294967295`。限死未发送队列会饿死 fq 的 pacing 队列，是多数 VPS 调优脚本里唯一明确负值的一项（低 RTT 下影响变小，但方向确定、改回零成本）。
- THP never（`echo never > /sys/kernel/mm/transparent_hugepage/enabled`）→ 保留。与网络无关，但对 MySQL/Redis 的延迟毛刺是实的。
- 单队列 virtio 网卡的 RPS 掩码（`/sys/class/net/<dev>/queues/rx-0/rps_cpus`）→ 保留。软中断分摊到多核，无害，高 pps 才有感知。
- 默认路由 `initcwnd/initrwnd 32` → 小请求首包多 22 个 MSS，微弱正收益，留删皆可。
- 其余（`tcp_tw_reuse`、`tcp_fastopen=3`、`tcp_slow_start_after_idle=0`、`vm.dirty_ratio`、`kernel.numa_balancing=0`）边际或纯装饰；`numa_balancing=0` 在单 NUMA 机器上没有任何作用。当前 `bbr-tuning` 的 11 行配置仍带了 `tcp_fastopen=3`、`tcp_slow_start_after_idle=0` 等边际项，属无害但不是主收益；核心永远是 bbr + fq + 缓冲上限。
- `tcp_max_tw_buckets` 不属于装饰：内核按内存自算（常见机器 26 万量级），脚本常把它写死成 65536。短连接密集型代理（订阅刷新、每次握手一个 TIME_WAIT）会撞上限并直接丢连接。判据 `nstat -az | grep TCPTimeWaitOverflow` 与 `ss -tan state time-wait | wc -l`；即便当下为 0 也要写回默认量级而不是留一个更小的值——这条属于「不动没事、动了变坏」。
- DNS 常被算进同一个「优化」包里：`ping` 只能粗筛，真实排名要在**持久 DoT 连接上**测稳态查询延迟——`ping` 12ms 的上游实际查询常见 19–43ms（解析器排队），同城 `ping` 0.8ms 的查询 0–3ms。方法与脚本见 `references/dns-resolver-tuning.md`。DoT 只影响宿主机自身解析，不改变走代理的客户端 DNS，答的时候必须分清这两件事。

### 换内核装 BBRv3 值不值

- BBRv3 不在主线；XanMod 把它 patch 进 LTS 且只发 x86-64 构建。ARM 机器上装不上不是脚本 bug，是上游没有构建——这类机器的收益只能来自功能 3 那一层。
- v3 的目标是公平性与丢包下的收敛（压低 inflight_hi、不再把队列顶死），**不是提速**。干净路径上单流峰值与主线 BBRv1 落在噪声里；高丢包、多流共存时 v3 更稳但单流常略低。为「更快」换内核＝心理收益，真实收益是新内核的补丁与新 TCP 栈。
- 代价是把「改两行 sysctl」变成「每次内核更新要重启一次」，代理机上重启等于全部容器/面板断一次。频率按月或按 CVE，不是每次进菜单都跑一遍。
- 同机 A/B 只花两次重启：装了双内核的机器（Debian 自带 `tcp_bbr.ko`＝v1，XanMod `CONFIG_TCP_CONG_BBR=y` + `/sys/module/tcp_bbr/version=3`＝v3）用 `grub-reboot` 切另一套内核跑同一组 iperf3，唯一变量就是 CC 版本，必须同机同线同参数；`/lib/modules/*/kernel/net/ipv4/tcp_*.ko` 一眼看出哪套内核带 bbr 模块、哪套编译进内核。
- 答「v3 占用是不是比 v1 高」用每连接字节数说话：`struct bbr` v1 ≈104B、v3 ≈144B（多出 inflight_hi/lo、bw 滤波、undo 三元组、ECN alpha、PLB 状态），每连接 +~40B，千级并发才 40KB 量级；CPU 每 ACK 计算量更大但 v3 有 `try_fast_path` 快路径，代理机负载下落在噪声里。struct 大小无需编译器——从两份源码按 C 布局规则推（bitfield 组凑满 32 位整字、u64 按 8 对齐、`struct tcp_plb_state` 带 `__packed__`；依赖定义分别在 torvalds `include/linux/win_minmax.h` 与 google/bbr v3 的 `include/net/tcp.h`，`include/linux/minmax.h` 里没有 `struct minmax`）。
- XanMod 的 v3 补丁把行为参数写成 `static const`（`bbr_loss_thresh`＝2% 丢包即回退 inflight、`bbr_inflight_headroom`＝15% 管道余量），不暴露 `net.ipv4.tcp_bbr_*` sysctl（`ls /proc/sys/net/ipv4/ | grep -i bbr` 为空）——v3 行为不可调，想要 v1 那种丢包盲打只能换内核，不值得为这点折腾。
- 判「BBR 版本对这台节点重不重要」先看流量方向：BBR 只作用于本机为发送端的流。直连落地节点（面板 node 的 `chain_proxy_node_id` 为 null 且无转发链）的全部下行数据都由本机经跨洋回程腿推给用户——恰是全链路最差的一段，「落地机不用管 BBR」是误判；收益口径同上（稳而非快），别宣传成全面升级。

### 判定机器实际在跑的是 BBR v1 还是 v3

`sysctl net.ipv4.tcp_congestion_control` 回显 `bbr` 区分不了版本——google v3 补丁沿用注册名 `bbr`。内置编译时（XanMod 是 `CONFIG_TCP_CONG_BBR=y`，`modinfo tcp_bbr` 显示 `(builtin)`）没有模块版本可读，但 `/sys/module/tcp_bbr/version` 在部分 XanMod 构建上仍存在且回显 `3`——判版顺序：先 `cat /sys/module/tcp_bbr/version`，非空即定版（builtin 构建也可能可读）；为空才落到 **kallsyms 符号与源码比对**。kallsyms 三个 v3 判据符号在已确认 v3 的内核上也可能一个都不出现，缺席一律判「未知」，不许回退成 v1：

1. 远端取符号集：`grep -oE ' (t|T) (bbr_[a-z_0-9]+)' /proc/kallsyms | awk '{print $3}' | sort -u`。
2. 拉三份 `net/ipv4/tcp_bbr.c` 对照：torvalds 主线（v1）、google/bbr 分支 `v2alpha`（v2）、google/bbr 分支 `v3`（`https://raw.githubusercontent.com/<owner>/<ref>/net/ipv4/tcp_bbr.c`）。
3. 判据：`bbr_skb_marked_lost`、`bbr_handle_inflight_too_high`、`bbr_check_time_to_probe_bw` 三个函数主线 v1 与 v2alpha 都没有、仅 v3 有——kallsyms 里出现任意一个即 v3（实测 XanMod 内核三个全中）。

坑：
- google/bbr 仓库的 v2 代码在 `v2alpha` 分支，拉 `v2` 分支 404 返回一个 14 字节的 404 页面（先 `wc -c` 验文件大小，别拿空文件当比对基准）；v3 在 `v3` 分支。
- kallsyms 只列非 inline 函数：符号**在场**才能定性，符号**缺席**证明不了版本（可能被编译器 inline 掉）。
- 从源码提函数名别用严格的 `^static … name(` 正则——声明跨行、格式差异会漏抓符号，误判成「三个源码都没有」；直接按子串计数核对。

## 3. 别把「厂商要求」误判成调优迷信

`vm.overcommit_memory=1` 在有 Redis/Valkey 跑 RDB `save` 的机器上是官方要求（fork 时避免分配失败），不是废话。先 `docker ps --format '{{.Names}}\t{{.Image}}' | grep -iE 'redis|valkey'` 与 `redis-cli config get save` 确认在跑什么，再决定留还是删。反过来，一个参数由本机不存在的组件「辩护」时，直接标成装饰。

## 4. 改的顺序与回滚

- 先快照：被改的键（`sysctl -a`）、`tc qdisc show`、原 conf 文件各留一份；目标文件先 `diff` 出来给人看再应用。
- 加载顺序坑：`/etc/sysctl.d/` 按文件名排序，同名参数后者生效。厂商镜像常带字母序靠前的 `local.conf`，调优文件要取 `zzz-*` 这类靠后的名字；`/etc/sysctl.conf` 永远最后加载，同名行会盖掉一切，改完必须搜一遍同名行并注释掉。
- **要盖掉的文件自己就叫 `zzz-*` 时，名字必须排在它之后**：两个 z 前缀比起第四段字符（`zzz-local.conf` 胜过 `zzz-bbr-ultimate.conf`，`l` > `b`）。挑名字时顺带考虑「生成方会不会重建那份文件」——只要稳定排在它后面，重建也翻不了盘。
- **落盘前逐键验存在**：`grep -oP '^[a-z][^=]+' f.conf | tr -d ' ' | while read k; do [ -w /proc/sys/${k//.\/\/} ] || echo MISS $k; done`。内核差一点某个 key 就不存在，整份 `sysctl --system` 会直接报错退出，这属于本可避免的失败。
- **`sysctl --system` 只写文件里列出的键，删掉的键不会回内核默认**：把某行从 conf 删掉，运行时值仍是旧值直到重启。真正「回正」必须显式写默认值（`tcp_notsent_lowat = 4294967295`、`tcp_max_tw_buckets = 262144`）或当场 `sysctl -w`。所以清理调优残留的方案不是「删行」，是「写回默认」。
- `sysctl --system` 之后再逐键 `sysctl -n <key>` 复核，别只看退出码。
- 开机恢复脚本里不要无条件 `tc qdisc replace dev X root fq`：机器上已有 HTB/CAKE 限速时，重启会把限速顶掉。正确做法是先 `tc qdisc show dev X` 判有没有非 fq 的根 qdisc 再决定覆盖，多队列网卡逐子队列设 fq。
- 回滚：留原 conf 与一条 `sysctl -p <原文件>` + 重启相关 unit 的命令序列。参数类改动不需要重启。

## 5. 结论怎么写

- 给差值，不给方案菜单：要么「对齐这 3 行」，要么「全删只留 bbr+fq + THP」。
- 交付物形状固定：一个 ≤20 行的 conf + 一个带备份/自动回滚/逐键校验的 `apply.sh`，零重启，先 `bash -n` 再问是否执行。不要顺手升级内核，不要给功能菜单。
- 差值落在测量噪声里时明说「什么都不动也成立」，不要为了产出行动而制造变更；用户常自己一句「算了，没必要」，那是正常结局，不是没听懂。
- 收尾把瓶颈指出来（RTT、重传率、单流吞吐的实测值），比再列十条参数有说服力。

## 6. 机群批量落地（当前方案）

批量统一走本 skill 的 `references/bbr-tuning.md` + `scripts/bbr-tune.sh`：

- 每台机用 `ssh-vps-manage` 的连接方式把 `scripts/bbr-tune.sh` 推过去，先 `status`，再 `apply`，`check` 必须返回 0；需要时 `revert`；
- 写 `/etc/sysctl.d/zzz-vps-net.conf`（排在已有 `99-*` / `zzz-local.conf` 之后）、注释 `/etc/sysctl.conf` 同名键、逐键回读、失败自动回滚；备份在 `/root/vps-bbr-backup/`；
- 旧的 `fleet-net-tune.sh` 已废弃，不要再用；旧机若残留 `tcp_notsent_lowat=16384`、`tcp_max_tw_buckets=5000` 等，按「写回默认」清理而不是只删行。

历史踩坑（仍值得验收时检查）：

- **`tcp_max_tw_buckets` 曾被旧脚本写死成 5000/8192**，多台机器实测都低于内核默认量级，还曾出现 `TCPTimeWaitOverflow` 计数增长（真实丢连接）；应恢复内核默认量级（约 262144）或按内存自算。
- **端口保留**：把当前 ≥1024 的监听端口写进 `net.ipv4.ip_local_reserved_ports`，避免临时端口占住服务端口导致「偶发一个节点起不来」。
- **缓冲 / DNS 上游按实测驱动**，不手写固定三家；DNS 选优口径见 `references/dns-resolver-tuning.md`。
- **限速与 fq 恢复脚本互斥**：任何开机 `tc qdisc replace dev X root fq` 都要先 `tc qdisc show dev X`，root qdisc 已是 htb/tbf 就跳过，否则重启会把限速静默抹平。
