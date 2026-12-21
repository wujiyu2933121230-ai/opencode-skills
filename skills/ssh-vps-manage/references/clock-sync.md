# VPS 时钟同步：诊断与 NTS 兜底

## When to Use（何时读）

`timedatectl` 显示 `System clock synchronized: no`；`chronyc tracking` 里 `Leap status: Not synchronised`；或外部编排面板/监控系统报 `time_offset_seconds` 非零 / 「服务器时间有误差」。

## 先判影响，再决定动不动

- 不依赖时钟：Shadowsocks（含 2022/2023 AEAD）、VLESS/Reality、Trojan（只看证书有效期）。
- 依赖：VMess（两端差 < 90 秒，十几秒能跑，漂过 90 秒整节点掉）、TOTP/Kerberos、日志时间线取证。
- 十几秒偏移**不是**「节点连不上」的根因。主机是 v6-only 时，连不上先查客户端有没有 v6、节点地址是不是 v6。
- 真正的损失是沉默累积：约 1 秒/天的漂移，一个月后开始打穿 90 秒容差。

## 诊断三步

1. **服务在跑但没同步**（注意区分「没装/没开」和「开了同步不上」）：
   ```bash
   systemctl is-active chrony systemd-timesyncd
   chronyc tracking | grep -E "Leap|System time|Stratum"
   chronyc sources | tail -6      # 全 ^? 且 Reach=0 = 一个源都没通
   ```
2. **测出站 UDP 123 是否可达**——IPv6-only 小机被封是常见真因，必须多源、v4/v6 各试，只试一个源会误判成 DNS 问题：
   ```bash
   python3 - <<'PY'
   import socket
   pkt=b'\x1b'+47*b'\x00'
   for h in ["time.cloudflare.com","time.google.com","ntp.aliyun.com","time.nist.gov"]:
       for fam in (socket.AF_INET6, socket.AF_INET):
           try: ai=socket.getaddrinfo(h,123,fam,socket.SOCK_DGRAM)[0][4]
           except Exception: print(h,fam,"dns-fail"); continue
           s=socket.socket(fam,socket.SOCK_DGRAM); s.settimeout(2.5)
           try: s.sendto(pkt,ai); s.recvfrom(64); print(h,ai[0],"OK")
           except Exception as e: print(h,ai[0],"FAIL",type(e).__name__)
   PY
   ```
   全 FAIL（v6 报 `TimeoutError`、v4 报 `OSError` 无路由）= 出站 UDP 123 被上游封锁。此时 `pool *.ntp.org`、`time.cloudflare.com`、aliyun/tencent **配了也白配**，别再往 chrony.conf 里加 UDP 源。
3. **找没被封的替代通道**：NTS（NTP over TLS，TCP 4460）与 HTTPS 通常畅通。先探 TCP 4460（`time.cloudflare.com` / `nts.netnod.se`）：通就用 NTS；连 4460 也不通才退到「HTTP `Date` 头低频兜底」（精度秒级够 VMess 用，但需自建校准任务，非首选）。

## NTS 配方（chrony 4.x，Debian 12 / Ubuntu 24.04 起标配）

```bash
cp -a /etc/chrony/chrony.conf /etc/chrony/chrony.conf.bak.$(date +%Y%m%d%H%M%S)
mkdir -p /var/lib/chrony/nts /var/log/chrony
cat > /etc/chrony/chrony.conf <<'CONF'
confdir /etc/chrony/conf.d
driftfile /var/lib/chrony/chrony.drift
ntsdumpdir /var/lib/chrony/nts
logdir /var/log/chrony
rtcsync
makestep 1 3
leapsectz right/UTC
server time.cloudflare.com nts iburst
server nts.netnod.se nts iburst
CONF
systemctl enable chrony && systemctl restart chrony
sleep 10 && chronyc -a 'makestep 1 3'
chronyc tracking | grep -E "Reference ID|Stratum|System time|Leap"
chronyc sources | tail -4
```

## 坑

- `ntsdumpdir` 目录必须存在且可写，否则 NTS 握手过了仍然不同步。
- NTS 的证书校验需要 `ca-certificates`；十几秒时钟偏差不影响证书有效期校验窗口。
- 配了多个 NTS 源只会有一个被选中（`^*`），其余显示 `^?` Reach=0 **不等于配错**。成功判据是 `Reference ID` 有值、`Stratum` 有数、`Leap status: Normal`。
- `rtcsync` 会把系统时钟刷进 RTC；之前 `timedatectl` 里 RTC 落后同样秒数的现象会一并消失，可据此复验。
- 面板类偏移（`time_offset_seconds`）是心跳时算的，心跳间隔 30~60 秒：**等 1~2 分钟、连续几次心跳都为 0 再宣布完成**，别在重启后立刻下结论。
