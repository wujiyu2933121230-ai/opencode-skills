# 失联 / 单协议族不通的分级排查

`ssh-vps.sh status` 返回 `offline` 只说明“配置中的 SSH 端口探不通”，不等于机器死。按下面的顺序逐级收敛，每级都能独立下结论，别跳级也别边查边改。

## 1. 分级顺序（每级都要留证据）

```bash
SKILL_DIR=/path/to/ssh-vps-manage   # 改成实际安装目录
VPS_SH="$SKILL_DIR/scripts/ssh-vps.sh"
bash "$VPS_SH" status --all                      # 先分清是个例还是全网，其他机器在线即排除本机出口
bash "$VPS_SH" status <alias>
```

0. **先把口头代号对齐到别名**：机群里常有共享子串的别名（例如两个不同商家都带同一线路号后缀）。用户说某个线路代号被墙时，先 `grep -A2 '^Host ' ~/.ssh/vps.config` 全量列出候选、逐个实测，再下结论；按错的别名测出的「全通」会被当成用户误判，实际是测错了机器。名字里带线路号（9929/CN2/CMI）只是线路标签，不是唯一标识。
1. **本机出口**：`ping -c5 -W2 <ip>`；`timeout 10 bash -c 'cat </dev/null >/dev/tcp/<ip>/<port>'`（对 22/80/443/自定义 SSH 端口都打一遍）。
2. **第二个观测点**：在另一家商家的在网 VPS 上复测同一目标（`bash "$VPS_SH" connect <peer> "..."`）。只从一个出口测出的“不通”不作结论。
3. **多点外部探测**（check-host.net，见下）。
4. **另一协议族**：该机若有 IPv6，立刻用 v6 直连 SSH。能进就说明机器活着，问题只在 v4 路径上——这是最快见效的一步。
5. **机内分层**：`ip -4 addr` / `ip route` / `ip neigh` / `ping -4 <网关>` / `ping -4 8.8.8.8` / `curl -4`。网关 ARP 与 ICMP 通、但下一跳不通 = 二层正常、上游路由或黑洞；此时不要怀疑本机防火墙。
6. **抓包定论**：远端起抓包，本地打流量，再读文件。
   ```bash
   ssh ... 'nohup timeout 22 tcpdump -ni eth0 -c 60 "icmp or tcp port <port>" > /tmp/cap.txt 2>&1 & echo STARTED'
   # 本地：ping 3 次 + 对目标端口做 2~3 次 /dev/tcp 连接
   ssh ... 'grep -v "^tcpdump" /tmp/cap.txt | head -30'
   ```
   一个入向包都没有 = 包根本没到机器，责任在机房侧。机器上没有 tcpdump 时不要先装包，改用 2.6 的 INPUT 计数器 + `ss -tan state syn-recv`，结论强度相同。
7. **同段邻居**：从外部 ping 同 `/24` 的网关和 2~3 个地址。邻居也全不通 = 段级或宿主机级故障；只有本机不通 = 单 IP 黑洞（停机、suspend、被上游 null-route）。注意 ICMP 层面的「邻居全通」**证明不了段没被墙**（存在 ICMP 全放行、TCP 全断的形态）；用户问「同段有没有一起被封」时要走 2.4 的「邻居证书 CN → viewdns 测 80/443」法。
8. **重启关联**：`journalctl --list-boots --no-pager | tail -3`，再看上一次 boot 的尾部 `journalctl -b -1 -n 40`。出现 `systemd-poweroff.service` / `Reached target poweroff.target` = 有序关机（多为面板或宿主机操作），不是崩溃；重启后只有单一协议族不通，基本是机房侧地址或路由未恢复。

## 2. check-host.net 多点探测

```bash
UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"
R=$(curl -s -A "$UA" -H "Accept: application/json" "https://check-host.net/check-ping?host=<ip>&max_nodes=8")
ID=$(echo "$R" | python3 -c "import sys,json;print(json.load(sys.stdin)['request_id'])")
sleep 12
curl -s -A "$UA" -H "Accept: application/json" "https://check-host.net/check-result/$ID" | python3 -c "
import sys,json
d=json.load(sys.stdin)
for node,res in sorted(d.items()):
    r=(res or [None])[0]
    if not r: print(node,'pending'); continue
    ok=sum(1 for x in r if isinstance(x,list) and len(x)>1 and x[1]=='OK')
    print(node, 'ok=%d/%d'%(ok,len(r)), 'lat=%.0fms'%min([x[1] for x in r if x[1]!='OK']+[0]) if ok==0 else '')
"
```

- **必须带浏览器 UA**：`curl` 默认 UA 会被 API 直接 `403 Forbidden`（`urllib` 裸请求同样 403）。所有 check-host 请求都加 `-A "$UA"`。
- **测端口而非 ICMP 用 `check-tcp?host=<ip>:<port>`**：结果体是 `[{"time":x,"address":...}]` 字典，与 `check-ping` 的列表的列表不是同一形状，解析代码要分开写。
- 结果体是 **列表的列表**（`['OK', 0.42, target]` / `['TIMEOUT', 3.0]`），直接对元素做数值运算会 `TypeError: type list doesn't define __round__`。
- **个别节点会返回 0.3~0.4ms 的伪 OK**（本地劫持或代理代答），远低于物理可能的 RTT。只采信地理位置与 RTT 自洽的节点；其余节点一致超时即为有效结论。
- **归属判读（关键）**：境外探测点普遍超时 = 机器 / IP / 宿主机侧问题（宕机、面板或上游 suspend、null-route）；单纯的 GFW 封 IP 只挡国内方向，境外探测点仍能连通。别把“境外几乎全超时 + 偶发一个低质线路回包”写成“被墙”——定性错了会把用户引向“换机”而不是“先救机+工单”。同时对照**同商家另一台在网机器**：同商家其它机在线即可排除账号、欠费与整机房故障口径。

## 2.4 「国内能不能直连」——check-host 测不了，用 ping.pe 的大陆探针

check-host.net 的 54 个节点里没有任何大陆探针（只有 `hk1`），所以「国内访问 X 通不通 / 快不快」这类问题用它永远得不到答案。ping.pe 有 13 个大陆节点（腾讯：成都/重庆/广州/南京/上海；电信/联通/移动各一：江苏、丽水；阿里云：青岛/上海），用浏览器驱动它：

```python
new_tab("https://ping.pe/"); wait_for_load()
fill_input("#query", "<host>");          # ICMP
document.querySelector('#goButton').click()
# TCP 端口换成 https://ping.pe/<host>:<port>
```

读结果直接取 `document.body.innerText` 后按行过滤，两种页面的行格式不同：

- ping 页是 tab 分隔 `Geo ISP Loss Sent Last Avg Best Worst StDev`，大陆行以 `CN` 开头；
- TCP 页是自由文本 `China, Lishui\tChina Telecom\tConnection to <ip>:443 successful – 181.55 ms`，要按 `China` 匹配。

**ping.pe 的 TCP 页（`https://ping.pe/<ip>:<port>`，或 query 写 `tcp <ip>:<port>`）大陆行能不能用，按轮次判、不按先验判**：有的轮次方向分明（未被封 13/13 `successful`、被封 0/13），也遇到过整批假阴性——大陆行对 `1.1.1.1:443` 同样回 13/13 `failed`，而同一页其他大洲全 `successful`。所以别写「这条通道能做/不能做 TCP」这种能力断言，规则只有一条：**先确认 `Last TCP result … GMT` 时间戳已出现**（未完成的行也渲染成 failed/空），**再挂基线对照**：`tcp 8.8.8.8:53` 与 `tcp 223.5.5.5:443`，两者都应 13/13。基线不达标才作废本轮。**绝不能用 `1.1.1.1:443` 当基线**——它的 HTTPS 在大陆本来就常被干扰，基线全红会被误读成「探针不支持 TCP」，从而把一整轮真实的封锁数据扔掉（这条是硬纠错：曾据此错误作废了正确的结论）。基线通、目标全红才算证据。

判读规则（这些数字容易被误读）：

- **0% 丢包 + 181–240ms = 能直连，但绕路**。那是出境到境外 anycast/边缘的成本，不是“有国内节点”。要证明没有国内节点，比五个 DNS 视角（1.1.1.1 / 8.8.8.8 / 223.5.5.5 / 119.29.29.29 / 114.114.114.114）解析是否一致 —— 全部同一组 IP 就是没做国内调度。
- 单个节点动辄 2000ms（如某次南京 2184ms）是那一条探针的路由抖动，不是目标的问题；不要拿它当结论，也不要因为别人报“稳定”就忽略你自己链路上的慢节点。
- 反例同样重要：同一套探针测自建 CN2GIA 机器能到 139–199ms，比走 Cloudflare 快 30–70ms。给“要不要过 CF”这类选型提供依据时，两个目标都要测，只测一边等于没测。
- **同页重复查询会累积历史行**：`innerText` 里 `Connection to` 的行数会远超 13（出现过 172/173 这种分母），拿「成功 N / 总数」直接相除得到的是假比例。只取最新一轮：按 `Test started … GMT` / `Last TCP result … GMT` 时间戳切分，或每次重新 `goto_url` 到干净 URL 再读。复测同一 URL 读第二轮时取尾部切片最省事 —— `rows=[l for l in txt.split('\n') if 'China' in l and f'Connection to {ip}:{port}' in l][-13:]`，再数这段里的 `failed`。
- **别用固定长 sleep 等结果**：TCP 端口页从 `Test started` 到 `Last TCP result` 通常只 3–8 秒，判据就是那个时间戳出现；用 75–80s 固定等待会把 4 个目标的复核拖成 5 分钟。连续测多个目标时，每个 `goto_url` 后轮询 `innerText` 到时间戳出现即可往下走。
- **CN 行全空（只剩 `...` 尾）= 测试未完成，不是 100% 丢包**：等 `Last ping/TCP result` 时间戳出现后再读一次。把未完成的空行当全丢，会把结论直接推向「被墙」。
- **长循环里浏览器会话可能断**（`no close frame received or sent`）：`ensure_real_tab()` 后从未测完的那台继续，已写进文件的批次不受影响，别从头重跑。

**先定位自己的出口，再谈「墙」**：`curl -s ipinfo.io/json` 看本机在哪个国家/ASN。本机在境外时，本地 ping/tcping 全通只证明服务与 IP 活着，对「国内能否直连」零证据；反过来，境外探测点全红也只指向机器/机房，不指向墙。

**每次大陆探测都必须挂基线对照**：同一轮里加一个必然可达的目标 —— 用 `8.8.8.8:53` / `223.5.5.5:443`，不要用 `1.1.1.1:443`。基线也全红 = 方法失效，当场把这轮数据作废，不许把「目标全红」写成结论。**但别把「某个目标全红」反推成「探针失效」**：Globalping 的 `country:"CN"` 探针 ICMP 正常（rtt 44–263ms、地理自洽），它的 TCP/HTTP 全超时曾与 ping.pe 的结论完全一致（那个 IP 确实 TCP 全端口被封），当时因为拿该目标自己的 443 当对照而整批否定，属误判。判据是基线，不是目标。

**域级 80/443 是否被墙：viewdns Chinese Firewall Test**（只吃域名，裸 IP 回 “couldn't find that domain”；测北京/深圳/内蒙/黑龙江/云南五点，端口仅 80/443）：

```bash
curl -s -A 'Mozilla/5.0 … Chrome/124.0' "https://viewdns.info/chinesefirewall/?domain=<域名>" \
| python3 -c "import sys,re;h=sys.stdin.read();print('\n'.join('| '+re.sub(r'<[^>]+>','',x).strip() for x in re.findall(r'<td[^>]*>(.*?)</td>',h,re.S) if re.sub(r'<[^>]+>','',x).strip()))"
```

五点全 `OK` **不能**推出「该 IP 的 80/443 没被墙」——这个工具有假阳性：同一个 IP，ping.pe 的 13 个大陆节点测得 80/443 全 0/13，viewdns 却报五点全 `OK`。它的「北京/深圳/内蒙/黑龙江/云南」探测点并不在大陆或走了代理。用法降级为：只在没有 ping.pe 数据时做粗筛，**与 ping.pe 冲突时一律以 ping.pe 为准**。它也不支持自定义端口，给不出「某高位端口是否单独被封」的答案。

**段级封锁 vs 单 IP：拿同段邻居做对照**（用户问「同段其他机器有没有一起被封」时唯一能出结论的路径）。viewdns 只吃域名，先给邻居找出真实域名——从证书里取，不必查 whois：

```bash
# 1) 从境外扫同段哪几台开着 80/443。注意 /dev/tcp 只有 bash 支持，用 sh -c 会静默返回空，看起来像「整段没有主机」
for i in $(seq 1 254); do echo "198.51.100.$i"; done \
 | xargs -P 100 -I{} bash -c 'for p in 80 443; do timeout 2 bash -c "echo >/dev/tcp/{}/$p" 2>/dev/null && echo "{}:$p"; done'

# 2) 取 443 证书 CN = 这台机器上真实在跑的域名
 echo | timeout 8 openssl s_client -connect <邻居IP>:443 -servername <邻居IP> 2>/dev/null \
 | openssl x509 -noout -subject        # subject=CN = xxx.com

# 3) 逐个用 ping.pe 的 tcp 语法测 `tcp <邻居IP>:443`，13/13 即该邻居没被封（别用 viewdns，见下条假阳性）
```

判读：邻居用 **ping.pe 的 `tcp <邻居IP>:443`** 复测——邻居 13/13 通、目标全 0/13 = 封的是单个 IP，不是段（同时排除「搬去同段换台机器」这条无用的路）；邻居也全红才是段级封锁。取证书 CN 那一步只为找出邻居的真实域名、顺带核对它在跑什么，不是必须以域名去测。

- **通配域解析失败会伪装成封锁**：`nip.io` / `sslip.io` 这类「任意 IP 拼成域名」的服务在大陆 DNS 上解析不了，viewdns 单元格会渲染成 `timeout`/`FAIL`，与真封锁长得一模一样。判据是格子里出现 `communications error to <dns>#53: timed out` —— 那是探针自身解析失败，结论作废，换真实域名重测。
- **多台落在不同 /24、不同商家、不同端口却同时不通，最可能就是按流量特征批量封 IP，不是「客户端问题」**：GFW 识别到 REALITY/代理指纹后会对涉及到的 IP 逐个处置，命中互不相干的段是正常现象（实测过三台不同段、不同商家同时 IP 级 TCP 全封）。别用「不可能整齐同时命中」这个先验把 IP 级封锁排除掉——那会把用户引向查客户端，方向反了。正确顺序：每台先按 2.6 做多端口实测，用数据定性；客户端（订阅拉取、系统时间偏差 ±90s、软路由规则）只在多端口实测证明「网络层通」之后才进入排查。

**非标端口没有可用的大陆探针时，把判据交给用户的浏览器**：两个 URL —— 对照 `http://<ip>`（应回 301/页面）与目标 `http://<ip>:<port>`，让他回报错误原文。`ERR_CONNECTION_TIMED_OUT` = TCP 没建起来（端口/路径阻断）；`ERR_CONNECTION_RESET` / `EMPTY_RESPONSE` = 被 RST（主动干预）；`ERR_SSL_PROTOCOL_ERROR` 或「不支持 HTTPS」= TCP 已通，问题不在网络层。不要为了凑出一个数字反复重试已证明失效的工具：探测方法本身失效时，证据强度是零，交白卷比交假答案好。

**Globalping API 形状**：`POST https://api.globalping.io/v1/measurements`；`type` 只接受 `ping|traceroute|dns|mtr|http`（没有 `tcp`）；全局 `limit` 与 `locations[].limit` 不能同时给（回 `locations[0].limit is not allowed when a global limit is set`）；先 `GET /v1/probes?country=CN` 确认探针面再用。

**curl 分段读数 = 几个 RTT**：`conn` 约等于 1 个 RTT，`tls − conn` 约 1 个（TLS 1.3），`ttfb − tls` 约 1 个（请求往返），所以跨洋冷连接首字节 ≈ 3.7 个 RTT 是地理决定的，不是服务端问题；keep-alive 之后每条请求只剩 1 个 RTT。据此判断“该不该上中转”：能压的只有第一段 RTT，压不了的部分给网关做连接池。

`http` 这个子命令在免费版不可用（输入 `http <host>` 回 `Invalid command: http`），HTTP 状态码要用其他手段（客户端自测或目标机侧日志）取证。

## 2.45 被墙（中国大陆方向 TCP 阻断）的判定与取证

境外探测全通、从主控 SSH 正常，仍然可能是被墙 —— 只在有**大陆探针**时才测得出来，check-host 与主控出口都给不答案。

判定必须四项同时成立，缺一项就会误判成「机器故障」或「一切正常」：

1. **大陆 13 探针 TCP 全 failed**（`https://ping.pe/<ip>:<port>`，方法见 2.4）。
2. **同目标 ICMP 从大陆 0% 丢包、延迟正常** —— 说明线路与机器健康，被封的只是 TCP。
3. **多端口同时断**（80/443/<ssh_port> 各测一遍）：只断一个端口是端口级；全断才是 IP 级。IP 级封锁下**换端口无效**，别浪费时间试。
4. **机内无拦截**：`iptables -L INPUT -n -v` 与 `nft list ruleset` 里目标端口是 ACCEPT，`ipset list -n` 无地域集合，`fail2ban-client status sshd` 当前封禁 0。

**同机跑什么不能用来排除封锁**：实测过一台只跑 sshd + nginx + API 网关（80/443，无任何代理入站、无 xray 进程）的机器，照样被 IP 级封了约 7 天，80/443 一起断。所以「这台没跑代理」不能否定 IP 级阻断的判定；反过来也不能对用户承诺「只跑 API 网关就不会被封」—— 只能按 IP 段声誉、该 IP 上是否另有代理入站、流量规模给概率，且明确说明无法保证。

**回程丢弃的硬证据（无需装 tcpdump）**：在目标机 INPUT 链头挂带注释的计数器，触发大陆探测前后各读一次，`ss -tan state syn-recv` 看堆积。

```bash
# 挂计数器
ssh ... 'iptables -I INPUT 1 -p tcp --dport <port> -m comment --comment PROBETCP -j ACCEPT'
# 先用主控自己打一次做阳性对照，计数必须涨（不涨说明规则没生效，实验作废）
# 再触发 ping.pe 的 TCP 测试，复读计数
ssh ... 'iptables -L INPUT -n -v | grep PROBETCP; ss -tan state syn-recv | head'
ssh ... 'iptables -D INPUT -p tcp --dport <port> -m comment --comment PROBETCP -j ACCEPT'   # 用完必删
```

判读：计数大涨（如 29→878）+ `SYN_RECV` 里出现大陆源 IP = **SYN 到达、机器回了 SYN-ACK、客户端从未 ACK**，即回程被中间设备丢弃 → GFW 阻断成立，不是机器/机房侧问题。计数不涨则是去程被丢，责任在上游，走 2.5 的 BGP 判读。

## 2.5 上游 BGP 撤销 / 商家批量换 IP 事件

境外探测点全超时 + 同商家其余机器在线 + 段内邻居也全不通，也可能是**上游把整段 BGP 广播撤了**（既不是本机故障，也不是封 IP）。此时正确动作是等商家换发 IP，不要重装、不要迁移、不要重建。

- 先看商家公告 / 开工单确认是否有“网段路由异常、批量更换 IP”类声明。旧 IP 可能永远不回来，而磁盘与配置完好无损——按“机器还在，只是地址没了”处理。
- 拿到新 IP 后**先验证再改任何记录**：`ping`、SSH 端口、以及至少一个业务端口。socks5 类用 `curl -s --max-time 15 --socks5-hostname u:p@<newip>:<port> https://api.ipify.org` 确认出口 IP 就是新 IP。
- 改 IP 的清单要一次盘全（漏一项就表现为“部分服务好了”）：
  1. Cloudflare 各 zone 的 A 记录（`cf.py list <zone> --type A` 逐条过滤旧 IP，API 入口与面板域名最容易被忘）。
  2. `~/.ssh/vps.config` 里该别名的 `HostName`；`known_hosts` 用 `accept-new` 直接补新指纹，旧条目留着不影响登录。
  3. 各控制面登记的 IP：控制面板的 `remote_servers.ip_address` 会随 agent 反向重连**自动更新**，但 `nodes.clash_config.server` 是独立字段、要单独核对。
- **agent 自愈会掩盖“手工登记还没改”**：机器在新 IP 上起来后编排系统的 agent 自己拨回去，面板显示 connected、节点配置也同步了，容易误判“已恢复、无需处理”。DNS、SSH 别名、CPA `proxy_url` 这类手工登记项一个都不会自己变，必须逐项对账。
- 换发的 IP 通常**不带原机房的国内三网白名单**，先走普通国际线路：延迟与路由都会变差，且恢复时间不可控。对 socks5 出口只是速率影响，对国内客户端入口就是体验降级——别把它当长期入口。
- **新 v4 只能从机内取**：旧 IP 全丢包但 v6 还能登时，不要开单也不要重装，先结束在机器内部：`ssh -6 -p <port> root@<v6> 'ip -4 -o addr show scope global'` 读出当前 v4，再从外部复测 ICMP 与至少一个业务端口，通了才按上面的清单改 DNS / `vps.config` / 各控制面登记项。“ping 旧 IP 不通”从不是“机器没了”的证据。
- **host key 变了不等于换了机器**：v6 第一次连报 `REMOTE HOST IDENTIFICATION HAS CHANGED` 时，先用临时 known_hosts 连一次核对身份，不动真实文件：
  ```bash
  ssh -6 -i <key> -p <port> -o UserKnownHostsFile=<临时文件> -o StrictHostKeyChecking=no \
      root@<v6> 'hostname; ls /opt; docker ps --format "{{.Names}}|{{.Status}}"'
  ```
  hostname、业务目录、容器状态都对得上就是同一台（重装 sshd 或系统重建都会重生 key），确认后再 `ssh-keygen -R '[<v6>]:<port>'` 清旧条目；hostname 对不上就是地址被分给了别人，立即停手。别用删除 known_hosts 条目代替“先验证身份”。

## 2.6 「ICMP 通 + 国内 TCP 全断」= IP 级阻断的取证（免装 tcpdump）

下列四条同时成立 = **去程可达、回程被丢的中间设备阻断**（GFW 对大陆优化线路 IP 的典型形态：放行 ICMP、掐 TCP）：

- 大陆各探针 ICMP 0% 丢包、延迟正常且地理自洽（30–200ms）；
- 同一 IP 从境内打**所有**在 listen 的端口都失败；
- 境外（美/欧机器）直连该端口正常，机器 uptime 数周无重启；
- 机内该端口是 ACCEPT、无 ipset 地域封禁、fail2ban 当前封禁 0。

1. **先分 IP 级还是端口级**：把 `ss -ltnp` 里所有对外端口各打一遍（业务 80/443 + 自定义 SSH 端口）。全断 = IP 级 → 换端口无用。此时**先补测 UDP（见 2.7）**：UDP 通就在同一 IP 上换 UDP 协议（Hysteria2 / TUIC / mieru）即可恢复，不必换 IP、不必中转；UDP 也不通才是「换 IP / 走中转 / 域名套 Cloudflare」三条路。只有单端口断才是端口级。
2. **取证用 iptables 计数器**，不必装 tcpdump，任何机器都能跑：
```bash
iptables -I INPUT 1 -p tcp --dport <port> -m comment --comment PROBETCP -j ACCEPT
iptables -I INPUT 1 -p icmp -m comment --comment PROBEICMP -j ACCEPT
iptables -L INPUT -n -v | grep PROBE        # 记基线
```
3. **阳性对照必须在前**：先从本机（境外）连一次该端口，计数器必须上涨几十个包。不涨说明规则不在生效的链上（nft 与 iptables-legacy 混用、面板/防火墙的 nft 表先命中），这时的「零增长」是假阴性，不能拿去定性。
4. **触发大陆探测后读证据**：
```bash
iptables -L INPUT -n -v | grep PROBE      # 从基线大幅上涨 = 大陆 SYN 真的到了机器（只看字节数≈58/包即纯 SYN）
ss -tan state syn-recv | head             # 大量 SYN_RECV、来源是国内 IP = SYN-ACK 发出去了、ACK 永远回不来
iptables -D INPUT -p tcp --dport <port> -m comment --comment PROBETCP -j ACCEPT   # 用完必删
iptables -D INPUT -p icmp -m comment --comment PROBEICMP -j ACCEPT
```
5. **口径**：计数上涨 + SYN_RECV 堆积 = 入向正常、回程被中间设备丢弃；计数零增长 = 去程即被丢（更上游或机房侧过滤）。两者都写「该 IP 的 TCP 在中国方向不可达」，不要写成「机器故障」，也不要把「ICMP 通」当成没被墙的证据。
6. 定性后的处置与 2.5 的换 IP 清单相同（DNS / `vps.config` / 各控制面登记项），另加两条面向国内用户的即时缓解：SSH 走未封机器的 `ProxyJump`（见 `jump-host.md`）、网站/API 域名由灰云改橙云（注意 CF 免费版 100s 空闲超时会切断长流式响应）。

## 2.7 UDP 能不能通（决定「换 IP」还是「换协议」）

IP 级 TCP 全封之后，第一件要补的测量是 UDP —— GFW 常见处置是**只封 TCP、放行 UDP**，UDP 通就不必换 IP、不必加中转。

Globalping 的 CN 探针能测，但 `type` 里没有 `tcp`（只接受 `ping|traceroute|dns|mtr|http`），走 traceroute 的 UDP 模式：

```python
# POST https://api.globalping.io/v1/measurements
{"type": "traceroute", "target": "<ip>", "locations": [{"country": "CN"}], "limit": 3,
 "measurementOptions": {"protocol": "UDP", "port": <端口>}}
# 每 4s 轮询 GET /v1/measurements/<id>，最多 20 次到 status=finished
```

- `locations[].limit` 与顶层 `limit` 互斥，同时给回 400；traceroute 不接受 `hops` 字段（同样 400）。
- **判读**：`results[].result.hops[].resolvedAddress` 里出现目标 IP = UDP 包到达主机（目标没有 UDP 监听，内核回 ICMP port unreachable，traceroute 于是画出目标自己的地址）。路径停在出境前某一跳 = 该方向 UDP 被丢或路由不通。
- **单个探针失败不构成反证**：探针侧路由绕路很常见（停在 `6.6.50.2` 这类 DoD 网段，或停在云商自己的 `223.120.x.x` 出口）。三条探针里有一条打到目标就说明 UDP 路径存在；要证「UDP 也不通」必须三条全红且都停在境内。
- **目标机不需要有 UDP 服务**：无监听时回的 ICMP unreachable 本身就是「包到了」的回执，正是要的信号，所以不必为了测 UDP 去临时起监听。

**结论怎么用**：TCP 全 0/13 + UDP 到达 → 在同一 IP 上换 UDP 协议即可恢复，不必换 IP、不必中转。可选协议按本栈实际能力排，别按协议流行度承诺（例如 Hysteria2/mieru/TUIC 的支持度取决于实际安装的面板/内核版本）——按目标面板/服务实际支持的协议选择。**局限必须一起交代**：traceroute 打的是 60 字节小包，只证明「路径存在、IP 未被 UDP 侧丢弃」，不证明大流量 UDP 不被 QoS —— 要下「能跑」的结论必须实测吞吐后再报。

**mieru 有两个 UDP，别把 `udp: true` 当成已经走 UDP**（本栈最容易踩的坑）：

| 配置项 | 含义 | 能否绕 TCP 封锁 |
|---|---|---|
| `transport: "UDP"`（客户端） + `portBindings[].protocol: "UDP"`（服务端） | 传输层走 UDP | ✅ 这才是能绕过的开关 |
| `udp: true` | 允许代理 SOCKS5 UDP 流量（DNS/QUIC/游戏） | ❌ 与封锁无关 |

- 查节点先看 `parsed_config->>'transport'`：控制面板库里现有 mieru 节点是 `{"transport":"TCP","udp":true}`，即 TCP 传输 + 允许代理 UDP 流量，放在 TCP 全封的机器上照样不通。
- 官方 `protocol.md` 明说 **UDP 传输比 TCP 慢**（每段都要带 24 字节 nonce 并重新解密，服务端最多试 3 个 timeSalt；TCP 只在每方向首段带一次 nonce 后递增），正常情况推荐 TCP，只有 TCP 被封时才值得切。UDP 传输 `mtu` 默认 1400、最小 1280。
- mieru 的 `transport` 是否在面板暴露成可选项尚未验证（库里该字段只有 `TCP` 一个取值）；但 HY2 是面板一等公民，要走 UDP 优先选它，不必先攻这个开关。

## 2.8 解封复核与封锁期临时改动的回滚核对

用户说「解封了 / 通了」时用封锁时同样的探法复测，不采信口头结论；反向同样要做 —— 确认封锁期为绕封做的临时改动该不该收回。

1. **两轮实测**：原封锁端口（SSH 端口）与所有业务端口（80/443）各自跑两轮 ping.pe 大陆 13 节点，每轮等 `Last TCP result … GMT` 出现再按尾部 13 行切片统计（写法见 2.4）。
2. **判读**：整轮 13/13 = 已解封；**单个节点单轮 `failed`、或个别节点 1200ms 级延迟，都不算残留封锁** —— 同一目标第二轮 13/13、延迟回落到正常区间即看作抖动（实测过 443 第一轮 1 failed + 两条 1200ms，第二轮 13/13 且上海回 156–224ms）。只有整轮大面积 failed 才是仍封锁；反之也别拿第二轮的好结果去抹掉第一轮整轮全红的证据。
3. **机内复核**（证明封锁期没人动过机器）：uptime 未缩短（无重启）、`systemctl is-active ssh 自建 agent nginx`、`ss -ltnp` 业务端口仍在监听、`iptables -S INPUT` 与封锁期一致。
4. **回滚清单**：封锁期两项常见缓解逐条核对，别默认「应该没动」——
   - SSH 跳板：先看 `stat -c %y ~/.ssh/vps.config` 的 mtime 是否早于封锁起始时间 —— 没被改过就证明封锁期没加过跳板，无需摘除；确实加过则删掉对应别名块里的跳板指令，再带 `-o ControlMaster=no -o ControlPath=none` 复验直连（复用中的长连接会跳过认证，给出假阳性）。
   - 灰云站点的 `proxied` 标记：封锁期把 A 记录改 CDN 代理的，解封后改回直连（大陆直连优质线路通常会更快，CDN 免费版还可能因空闲超时切断长连接）。查法：用 DNS 服务商控制台/API 导出记录，核对 `proxied` 字段s?name=<fqdn>` 读 `result[].proxied`（令牌由工具层注入）。**别在单行 bash 里 `set -a` 加载 .env 再拼 curl**：这个 .env 有未加引号的值，bash 会报 `command not found`，再叠嵌套引号则是 `unexpected EOF`。
5. **台账同步**：解封确认后更新项目记录（状态、两轮实测数据与回滚项核对结论）与资产台账里的待处理条目。
6. **规律**：同日不同商家、同属大陆优化线路（HK / CN2GIA / 9929）的 IP 会被一起处置，实测过约 7 天整后自解（定时解除，不是人工复核）。扩容时别把同类线路 IP 压在同一商家或同一段，避免下次整批同时失联。

## 3. 跌机时刻从监控库取（Docker 部署的监控容器）

容器常无 shell（`docker exec ... sh` 报 executable not found），直接读宿主机上的库更省事，且必须用只读 URI 避免锁库：

```bash
python3 - <<'PY'
import sqlite3,datetime
c=sqlite3.connect("file:/var/lib/docker/volumes/monitor_monitor-data/_data/monitor.db?immutable=1")
ts=lambda x: datetime.datetime.fromtimestamp(x).strftime('%m-%d %H:%M') if x else None
for r in c.execute("select id,name,ip,last_seen,down_since from node"): print(r[0],r[1],r[2],ts(r[3]),ts(r[4]))
for r in c.execute("select node_id,ts,cpu,mem_used from metric where node_id=? order by ts desc limit 3",(3,)): print(ts(r[1]),r[2])
PY
```

- 有用表：`node(last_seen, down_since)`、`metric(ts,cpu,mem_used,disk_used)`、`metric_hour`、`ping_hour(answered,lost,latency)`、`ping_record`、`ping_task(target,interval)`。节点挂载路径可用 `docker inspect <monitor容器> --format '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{"\n"}}{{end}}'` 查。
- `node.ip` 常存的是 **IPv6**，v4 全断时 `down_since` 仍可能为空、指标继续上报——不要因为“监控还在收数据”就否定 v4 故障，先看指标走的哪个家族。

## 4. 判读要点与陷阱

- **别名后缀同名必须先精确匹配商家**：用户说「9929 被墙」时，可能是 `providerA-9929`（`203.0.113.10`，0/13 全断），而同后缀的 `providerB-9929`（`203.0.113.20`）当时 13/13 全通——按后缀猜机器会得出完全相反的结论。同批探测里两台同名机器的结论相反是正常的，别以为探针坏了。
- **`status` 报 offline 多半只是端口不对，不是失联**：配置里写的旧端口探不通、而 22 能密钥登录、ICMP 正常，说明机器活着，是加固没生效或被重装回默认端口。先 `ss -ltnp | grep sshd` 看真实监听端口，再决定用 `port <alias>` 切回去；按“失联”去查机房、重启、开单会把简单问题升级成事故。
- **先 ICMP 后端口，但 ICMP 通不等于没被墙**：ICMP 通只证明线路与主机活着，把范围收到「TCP 路径」与机内监听，不能据此排除中间设备阻断——存在「ICMP 全放行、TCP 全端口境内不可达」的封锁形态（大陆优化线路 IP 最常中招，取证见 2.6）。ICMP 全丢才进多点探测与 BGP 判读。
- **`ssh-vps.sh connect` 会挂到工具超时**：目标不可达时先手工 `ssh -o ConnectTimeout=8 -o ControlMaster=no -o ControlPath=none` 试一次，确认不通再决定后续，不要拿 300s 的工具预算去等一次注定失败的连接。
- **宿主/网络自检类 unit 在断网期间反复失败是症状不是病因**（DNS 探测、解析器自检、`boot-watch` 一类）。看到 restart counter 一路涨到 9，先在报告里点明“等网络回来自行收敛”，不要为了消错去 stop/disable 它们。
- **包没到机器就别改本机规则**：`iptables -S` / `ip6tables -S` / `nft list ruleset` 只用来确认没有全局 DROP。抓包显示 0 入向包时，改防火墙纯属制造二次故障。
- **DNS 影响面先盘点再动**：导出所有 zone 的 A/AAAA 记录，过滤指向旧 IP 的条目，列出全部受影响域名（面板、API 入口都容易被忘）。
- **v6 临时顶替不是一行 DNS**：面板/模板生成的 vhost 只有 `listen 80; listen 443 ssl;`（仅 IPv4），v6 上 443 会被 `00.default.conf` 的 `default_server` 接管并回 `tlsv1 unrecognized name`（SSL alert 112），而 80 端口反而能回 200。要把 A 记录临时换成 AAAA，必须给对应 vhost 补 `listen [::]:80; listen [::]:443 ssl;` 再 reload，且客户端得支持 v6。
- **诊断闭环前不改任何东西**：失联类问题先给出“证据 + 根因归属（本机 / 机房 / 上游）+ 影响面”，把处置选项（临时切 AAAA、等机房修、迁移服务）并列给用户拍板；停机、迁移、改 DNS 都属于需要明确指令才动的动作。
