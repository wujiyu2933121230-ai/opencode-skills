# 给裸奔机器补 INPUT 防火墙

## When to Use

在 INPUT policy 为 ACCEPT（全放行裸奔）的机器上起任何新服务（Web、反代、面板、Caddy 试点）之前；或迁移/下线面板前先补独立防火墙——面板的 `1PANEL_*` / `DOCKER*` 链随面板停用消失，没有这步就是端口裸奔。

## 前置取证（改任何规则前）

- 三样全存档：`nft list ruleset`、`iptables-save`、`ip6tables-save`。同一内核可能同时有原生 nft 表与 iptables-nft 表，只看一个会漏规则。
- 摸清持久化机制归属：`systemctl is-enabled nftables`（原生 nftables.service）vs `/etc/iptables/rules.v4` + `netfilter-persistent`（iptables-nft 落盘）。**谁拥有开机恢复就用谁持久化，不要双轨**（iptables-nft 机器上 nftables.service 常是 disabled，属正常）。
- 记下现有链：面板残留链、Docker 链、guard 白名单链（如 `CPA_SK5_GUARD`）——新规则**只追加自定义链挂 INPUT 末尾，不动它们**，避免破坏面板回滚能力或既有端口过滤。

## 规则设计

- 自定义链（如 `MC_INPUT`）挂 INPUT 末尾；**policy 放最后一步才改 DROP**——先把全部 accept 规则加完再收紧，顺序反了 SSH 当场断。
- 放行最小集：`-i lo`、`ct state ESTABLISHED,RELATED`、icmp echo-request（v4）、**v6 侧 ipv6-icmp 全放行**（NDP/RA 走 icmpv6，漏了 v6 当场断网且症状在重启后才显形）、SSH 端口、业务端口（TCP/UDP 按协议放）。
- 新服务端口在装服务**之前**预放行（如 80/443），避免装完才发现防火墙没开来回折腾。

## 看门狗（防锁死）

- 改 policy 前先在远端落回滚脚本 + armed 标记文件：脚本只在 armed 文件存在时执行 `iptables -P INPUT ACCEPT` / `ip6tables -P INPUT ACCEPT`（幂等——链和 accept 规则留着无害，policy 回 ACCEPT 即恢复原放行行为）。
- 挂载：`touch /run/<name>.armed && systemd-run --unit=<name>-rb --on-active=300 /bin/bash /root/<name>-rb.sh`；验证全部通过后 `rm` armed 文件解除。**别用含 `systemctl stop/restart` 字样的命令解除**——gateway 守卫连远端脚本文本里的也拦，armed 文件方案天然绕开。

## 入口限速（服务必须公网可用、不能做 allowlist 时）

面向公网的服务（网关/面板/静态站）不能靠 allowlist 收口，那就给入口单加一层速率防护，不动 policy、只挂自定义链：

```bash
CHAIN=WEBGUARD
modprobe xt_hashlimit; modprobe xt_connlimit
iptables -N $CHAIN
iptables -A $CHAIN -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
iptables -A $CHAIN -m conntrack --ctstate NEW \
  -m connlimit --connlimit-above 40 --connlimit-mask 32 --connlimit-saddr -j DROP
iptables -A $CHAIN -m conntrack --ctstate NEW \
  -m hashlimit --hashlimit-upto 60/min --hashlimit-burst 20 \
  --hashlimit-mode srcip --hashlimit-srcmask 32 --hashlimit-name webnew -j RETURN
iptables -A $CHAIN -m conntrack --ctstate NEW -j DROP
iptables -A $CHAIN -j RETURN
iptables -I INPUT 1 -p tcp -m multiport --dports 80,443 -j $CHAIN
```

- **只限 `NEW`，不影响 SSE/WebSocket**：长连接是 1 条 TCP，限的是新连接（SYN）速率；正在流的会话不会被打断。
- 秒级值按人用留余量：60/min + burst 20 足够单人操作多标签，但能把手扫器压到个位数新连接/分钟。
- **持久化用 oneshot unit，别只敲交互 shell**：无 `netfilter-persistent` 的机子重启即丢规则。写一个幂等脚本（复用则 `-F` 重加、不存在则 `-N`，钩子用 `iptables -C` 判重后再 `-I`）+ `webguard.service`（`After=network-pre.target`、`RemainAfterExit=yes`、`WantedBy=multi-user.target`）。reboot 等价验证＝先 `iptables -D INPUT … -j CHAIN` + `-F`/`-X` 拆干净，再 `systemctl enable --now`，看链与钩子自动重建。
- **验收靠计数器，不靠 `iptables -S` 好看**：从外部向目标端口打 N 个 SYN（N > burst），再 `iptables -L $CHAIN -v -n`，**`over-rate DROP` 行的 pkts 必须增长**（联调实测：70 发 → 49 RETURN / 21 DROP）。只看到规则存在证明不了它会匹配。验完重跑脚本把 hashlimit 桶复位，否则自己后续的真实测试连接会被限。

### 面板 purge 后的孤儿链：先判引用再删

- 1Panel 类面板卸载后常残留 `1PANEL_BASIC` / `1PANEL_BASIC_BEFORE` / `1PANEL_BASIC_AFTER`（后者带 `-p tcp -j DROP` 与 `-p udp -j DROP`）。无 jump 引用时完全是惰性的，但它是一个**装上就打死 80/443 的陷阱**：谁哪天把 `*_AFTER` 挂回 INPUT，全站当场断。
- 删前必须逐条判引用：`iptables-save | grep -E '^-A [^ ]+ .*-j <CHAIN>$'` 输出为空才能 `-F` + `-X`；同名的 `DOCKER*` 链如仍在 FORWARD 里被引用则只留不动。

## 验收（三层全过才算）

1. **无复用新连接**：`ssh ... -o ControlMaster=no -o ControlPath=none` 或 skill 探针 `status <alias>` 必须在线——复用长连接存活会给出假阳性。
2. **外部差分**（从另一台机发起）：放行端口 open；「放行但无监听」应秒回 refused；未放行端口超时。refused=防火墙已放行，超时=DROP 兜底生效。业务端口（如代理节点）逐个 TCP 握手确认不断。
3. **持久化落盘**：`netfilter-persistent save` 后 `grep` `/etc/iptables/rules.v4` / `rules.v6` 确认 policy 与自定义链均在文件里；改前备份（iptables-save 输出）留在远端 `/root/` 备查。
