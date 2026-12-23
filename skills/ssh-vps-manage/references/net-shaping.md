# 机器级限速：htb + fq，先把 root qdisc 的所有权讲清楚

## When to Use

要给一台机做整机速率上限（不是按用户/按端口的计费限速，那是面板的活），或要评估别人脚本里的 tc 限速值不值得用。

## 1. 结构

出口（限用户下行 / 落地机对外发送）：

```
tc qdisc add dev eth0 root handle 1: htb default 10
tc class add dev eth0 parent 1: classid 1:10 htb rate Xmbit ceil Xmbit \
    burst Nkb cburst Nkb quantum 1500
tc qdisc add dev eth0 parent 1:10 handle 100: fq maxrate Xmbit
```

- 类下必须挂 fq：BBR 的 pacing 靠 fq，root 换成 htb 后不补 fq，吞吐直接塌。
- `quantum 1500` 必给，否则 tc 报 `quantum of class is big. Consider r2q change`——高 rate 下用 r2q 反推的 quantum 是荒唐值。
- burst/cburst ≈ 10ms 的令牌量（`rate_mbit × 10 / 8` KB），clamp 64–1024KB；太小会把 TSO 超级包整包丢弃。
- maxrate 与 htb rate 取同值即可，实测没有额外损失。

入口（限用户上行 / 别人打进来）必须走 ifb：`modprobe ifb` → `ip link add ifb0 type ifb; ip link set ifb0 up` → ifb0 上另建一套 htb → `tc qdisc add dev eth0 handle ffff: ingress` → `tc filter add dev eth0 parent ffff: protocol all u32 match u32 0 0 action mirred egress redirect dev ifb0`。只做出口是常见的一半。

## 2. 实测基线（单流，跨城 ~900Mbps 链路）

| 设定 | 实测 | 效率 |
| --- | --- | --- |
| 100 / 200 / 500 Mbps | 94 / 187.5±0.2 / 466 Mbps | 93–94% |
| 入口 100 Mbps（ifb） | 79–100 Mbps | 79–100%，抖动大 |
| remove 之后 | 回到不限速基线 | — |

入口偏低是因为丢包由 ifb 侧制造、发送端拥塞控制恢复更慢；入口不要承诺精确。

## 3. 测量本身的坑（比 shaper 更容易出错）

- 服务端必须多线程 accept。单线程服务端在客户端断开后仍阻塞在上一条连接的 `sendall` 上，新连接排队 → 实测随机掉到 20 多 Mbps，看着像整形器把连接打崩，而 `tc -s` 显示 `dropped 0 overlimits 0`。**先排除测试工具，再怀疑 shaper。**
- 先测不限速基线再上限速，否则分不清「线路就这点」与「限到这点」。
- 并发流的 `speed_download` 是各自平均期内的速率，不能相加当总带宽。
- 验完要 `remove` 并复测一次基线；命令返回 0 不等于还原成功。

## 4. 所有权与共存

- root qdisc 只有一个。读 `tc qdisc show dev X` 的 root 类型：`fq|fq_codel|pfifo_fast|noqueue|mq` 才算内核默认、可以接管；遇到别人的 `htb`/`tbf`（典型是代理面板下发的限速）必须先拒绝，`--force` 才覆盖。
- 与 sysctl 调优不冲突：`net.core.default_qdisc=fq` 只影响新建队列，不会改写已存在的 root qdisc。
- 和面板的 per-user 限速互斥：两层 htb 不是取较小值，而是互相顶掉，面板上的数字随之失真。要限速只在一个地方做。
- **反过来也成立：别人的「开机恢复」会静默拆掉你的限速。** 某些调优脚本生成的 `/usr/local/bin/*-apply.sh` 常是无条件 `tc qdisc replace dev $dev root fq`，由 oneshot 单元在开机执行——手装的 htb 每次重启都被换回 fq，表现是「设过的限速过几天自己没了」。接管前先 `grep -n 'root fq' /usr/local/bin/*apply*.sh` 与 `systemctl cat '*persist*'`，给那行加护栏（`_rt=$(tc qdisc show dev "$dev" | awk '$1=="qdisc"{for(i=1;i<=NF;i++) if($i=="root"){print $2; exit}}'); case "$_rt" in htb|tbf) continue;; esac`），原文件备份成 `.bak.<时间戳>`。
- **接管别人的 htb 要连它的 state 一起处理。** 菜单式限速脚本的归属记录一般是 `/var/lib/` 下的状态文件（如 `.../tc-fq.state`，记 DEV/RATE/BURST/FORCE；以脚本内容和 `systemctl cat` 为准），而且**常常没有对应的 systemd 单元**——即那份限速本来就不持久。`--force` 覆盖后把旧 state 改名 `.bak`，否则原工具仍认为自己拥有该设备，下次被调用时会去删「它的」队列，连带删掉你的。

## 5. 持久化与还原

- 限速默认不持久化（除非原工具自带状态文件 + 开机单元）：要开机保留就自己写一个 oneshot 单元：`ExecStart=<bin> _boot` 读状态重放，`ExecStop=<bin> remove --keep-state`。动手前先看 `/var/lib/` 下有没有现成的限速状态/快照文件，别覆盖别人的。
- `remove` 要把 ingress qdisc 与 ifb0 一起删掉、root 换回 `fq`、并 disable 单元；只删 htb 会留下一个空的 ingress 钩子。

## 6. 脚本坑

- `local m=$1 b=$(( m * 10 / 8 ))` 在 `set -u` 下报 `m: unbound variable`——同一条 `local` 语句里的展开先于赋值完成。拆成两行。
- 远端执行时宁可把测量/改配置写成脚本 `push` 过去再 `bash file`，也不要在 ssh 参数里塞多层引号的复杂命令：`&`、`$()`、`%{}` 叠在一起时，失败方式是「立刻返回、读数为 0」，而不是报语法错——这种静默失败最难判。

## 7. 口速从哪来、限速值怎么定

限速值 = **标称 × 95%**：让整形器成为唯一排队点，端口处不再排第二次。1G 口不给 500 的上限没有意义，100M 口给 500 等于没设。

标称带宽通常不在台账里（配置列是 `1C1G10G` 这种 CPU/内存/磁盘，`455M`/`512M` 是内存），面板的服务器记录也只有「采样瞬时速率」和「月流量上限」，没有端口带宽。**别按套餐名或商家口碑猜**。顺序是：查台账 → 没有就列出全部机器让用户逐台报数 → 报数后与实测互校（实测应落在标称的 90-100%；差太多说明口径不同或线路没跑满）。

实测口速（单流不够，必须并发）：

- 用 DataPacket 就近 POP：`https://<pop>.download.datapacket.com/100mb.bin`，pop 取 `hkg sin tok lax sfo nyc chi fra` 等。
- 先单流 100MB，再 12 流跨 3 个 POP 并发（`xargs -P12 -I@`）。
- **判读：多 POP 多流不超单流 ⇒ 瓶颈在本机端口，不是地理距离。** 这时单流值就是这个口的量级。
- **别对 `speed.cloudflare.com` 做并发冲刺**：连续几轮后它返回 403、body 只有一个 `0`，`-w '%{speed_download}'` 读到 0，整批读数全变零，看着像全机群同时掉速。读数为 0 时先打 `-w '%{http_code}'` 和 `-D` 看状态码再换源。
- 这类测速域名可能只回 AAAA；批量脚本里显式 `-4`（v6-only 机器 `-6`）。

## 8. 什么时候才该用（只建议优化线路）+ 配套脚本

- **只建议优化线路用**：CN2 GIA/GT、9929、CMIN2 这类以中国大陆为受众、晚高峰容易排队/丢包的线路。国际线路、大带宽、普通落地机不需要，不要默认给所有机器加上限 — **本 skill 的默认初始化不做限速**，由主人按机器单独决定。
- 配套 `scripts/net-limit.sh`（`status` / `apply --rate N` / `remove`，自带 `net-limit.service` 开机重放与 `/var/lib/net-limit/state`）：
  ```bash
  bash net-limit.sh apply --rate 285     # 标称 × 95%，自动按 10ms 令牌量算 burst
  bash net-limit.sh status
  bash net-limit.sh remove               # 恢复 root fq、删 state、disable 单元；无 state 时拒绝（--force 才按网卡清）
  ```
- `remove` 只在 state 记录的网卡上、且 root 仍是本脚本的 `htb 1:` 时才拆 root；state 丢了会直接拒绝，不会误删面板或别的脚本的队列（要清理别人的 htb 用 `remove --force --iface X` 并先看类型）。
- 限速后 root 变成 `htb 1:` + 子类 `fq maxrate`（保留 BBR pacing）；`apply` 前先看 `status` 的 root qdisc 所有权，与面板 per-user 限速二选一。
- 影响面：限速同时会把排队点挪到本机，晚高峰更稳、丢包/重传更少；但长期满速下载会被卡在设定值。先在单台试，观察 `tc -s qdisc` 的 dropped/backlog 与 `nstat TcpRetransSegs` 再决定是否铺开。
- 验收清单：① 先测不限速基线，再测限速值；② 入口实测约 79–100%，不承诺精确；③ `tc -s qdisc` 看 dropped/overlimits/backlog，`nstat -az TcpRetransSegs` 看重传是否上升；④ 验完 `remove` 后复测一次基线，确认回到不限速状态。
