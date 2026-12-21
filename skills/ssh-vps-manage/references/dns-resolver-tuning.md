# 宿主 DNS：先测再选，再保证它真的生效

## When to Use

用户问「哪个公共 DNS 快 / 为什么某家 DNS 慢 / 要不要配 IPv6 DNS / 要不要换 DoT」，或要把一台机器的解析上游从厂商默认换成自选。测法用 `scripts/dnsbench.py`。

## 1. 测法：只在持久 DoT 连接上测稳态

- `ping` 只能粗筛。真实排名要在**复用同一条 DoT 连接**上连发 N 次查询，报中位与 p95。
- 每次新起 `dig`/`dig +tls` 会把握手与进程启动算进结果：`ssl.create_default_context()` 每次重读系统 CA 库约 30ms，`dig` 的 Query time 也含握手——单发测出来的排序会被这个常数淹没。这类固定开销要在报告里点明「与上游无关」。
- 只看中位不够：同城 anycast 的 p95 常在 1ms 内，另一家会偶发 40–50ms 尾巴。代理机按尾巴选，不按平均值。
- 单发 `dig` 只用来验连通与证书：`dig +tls=<sni> +dnssec @<ip> <name>`——正常域名带 `ad` 标志、bogus 域名（`dnssec-failed.org`）应 `SERVFAIL`，两件事都成立才说明上游自己做了 DNSSEC 校验。
- 853 上 `ConnectionRefused` 说明该 IP 没开 DoT，记「不支持」，不要记成「慢」。
- 候选里留一条对照组：如果除了一家之外全部 10ms+，结论是那家在本城有机房，不是其它家都有问题。

## 2.「为什么某家慢」的标准答案

同在美国的两台机器一家 0.3–0.8ms、另一家 12ms，差的是**本地有没有节点**，不是对方拥塞：

- 用 stdlib raw socket 写个最小 ICMP traceroute（不装包）数跳数：同城 anycast 6 跳内到达，出城 13 跳。
- 12ms 这个量级对应「最近 PoP 在 700km 外」（芝加哥/达拉斯之于堪萨斯城），与口速、与拥塞无关。
- `ping` 与查询时间的落差是解析器内部排队：ping 12ms 而上游查询 19–43ms；同城那家 ping 0.8ms、查询 0–3ms。冷热对比更直白（同一域名 0ms vs 23ms、不存在的域名 3ms vs 39ms）。
- 必须与污染/限速切开：这是境内 peering 拓扑，不是被墙，也不是对方针对这台机。
- 影响面照实说：resolved 有缓存，只有冷查询付一次；个别域名仍 40–50ms 是对方权威 DNS 慢，不归上游。

## 3. IPv6 上游：按需加，只加等速的

- AAAA 记录与传输协议族无关：上游全是 IPv4 也照常返回 AAAA。所以「要不要 IPv6 DNS」不是解析需求，是**容灾**需求（v4 路径黑洞/限流时的第二条道）。纯 v6 主机才强制需要。
- 加之前先测 v6 路径与 853：`ping6` + `openssl s_client -connect [<v6>]:853 -servername <sni> -brief`（`TLSv1.3` + `Verification: OK` 才算）。
- 只加与 v4 等速的那家；同一家的 v6 常比 v4 慢一倍以上（29ms vs 12ms 这种），加了只会把每次冷解析拖长到超时。
- 关 IPv6 的功能（或手动禁 v6）执行后必须同步删掉 v6 上游，否则冷解析先吃一次超时。

## 4. 落地：Global `DNS=` 会被 link scope 静默压掉（头号坑）

现象最坑：改完 `resolved.conf` 的 `DNS=` 并 restart，`resolvectl status` 首屏显示 Global 已用新上游，**真实连接仍是旧的**——因为 eth0 有自己的 DNS 且带 `~.` 路由域，link scope 优先于 Global。

验收唯一标准：`ss -tnp | grep -E ':(853|53) '` 看真实对端 IP。`resolvectl status` 首屏不足以作证。

link DNS 的三处注入源，逐个找齐：

1. `/etc/network/interfaces.d/50-cloud-init` 的 `dns-nameservers` 行（cloud-init 生成；`/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg` 已存在时改动可跨重启保留）。
2. 调优脚本生成的开机恢复单元（如 `dns-restore-persist.service` → `/usr/local/bin/*-apply.sh` 里写死上游），每次开机重新注入。`systemctl is-enabled` + 读 ExecStart 才看得见。
3. DHCP / openresolv（`/etc/dhcp/dhclient.conf` 的 `ignore domain-name-servers` 能挡掉 DHCP 这一路）。

清理顺序（全程零重启，每步后立即验解析）：备份 → 删 interfaces 的 `dns-nameservers` 行 → `systemctl disable --now <unit>` → `resolvectl revert <iface>` → `getent hosts <name>` 验证，失败就 `resolvectl dns <iface> <旧上游>` 当场回滚 → 再 `ss` 确认对端已换。

裸 IP 与带名的区别：`DNS=9.9.9.9` 能加密但**无法校验证书**；`DNS=9.9.9.9#dns.quad9.net` 才验证。要验证就只能走 Global（link DNS 只接受 IP），这是「宁可清空 link DNS」的第二个理由。

排序按实测中位，且**交叉错开供应商**（同一家的两条会一起挂），4 条足够：主、备、主-v6、备-v6。

机群不要套用同一组上游：同一批候选在不同机房的可达性与排序完全不同（实测某台 Quad9 36ms 而 Google 4.9ms，另一台某家的 v6 DoT 直接不可达）。每台机自己跑一次基准再落盘，不要把一份统一列表发到所有机器。

下发顺序：写 `resolved.conf` → `systemctl restart systemd-resolved` → 再 `resolvectl dns <iface> <ip>#<sni> …`。per-link 设置被 resolved 缓存在 `/run/systemd/resolve/netif/`，重启不丢，所以这个顺序安全；反过来先下发再重启，重启瞬间会落回 networkd/DHCP 推的那组。

## 5. 验收与报告口径

- 冷查询对比用同一条 `resolvectl query --cache=no` 命令量改前改后（典型 47–54ms → 7ms）；再剥掉 CLI 开销——直连 stub `127.0.0.53:<53>` 的 UDP 查询才是解析器真实延迟（热缓存 0.1ms，冷查询 0.4–1.5ms）。`resolvectl` 进程启动本身约 6ms。
- 容器：抽 2–3 个 `docker exec <c> getent hosts example.com`，路径是 Docker 内嵌 DNS → 宿主 stub。
- `journalctl -u systemd-resolved -p warning --since '10 min ago'` 无输出才算收工。
- 报告必须写清「DoT 只影响宿主机自身解析，不改变走代理的客户端 DNS」。
- 交接两句话：重跑调优脚本可能把恢复单元重新 enable、把上游改回厂商值；重启后复验 `resolvectl dns`（link 应为空）与 `ss` 对端。
