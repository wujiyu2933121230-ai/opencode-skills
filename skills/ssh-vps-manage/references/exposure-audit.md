# 对外暴露面实测

## When to Use

用户问“哪些端口对公网开放 / 有没有裸奔的服务 / 面板能不能外网访问”，或要把服务清单写进台账、做下线前影响面盘点时读这篇。

判断“这台机器哪些端口真正对公网开放”。绑定地址、`docker ps`、`systemctl is-active` 都不算证据。

## 采集

每台（只读）：

```bash
ss -ltnpH | sed 's/  */ /g'                                        # 必须带 -p，否则没有进程名
systemctl list-units --type=service --state=running --no-pager --no-legend
command -v docker >/dev/null && docker ps --format '{{.Names}}|{{.Image}}|{{.Ports}}' || echo no-docker
```

批量：可自备一个只读采集脚本，从 `~/.ssh/vps.config` 的 `Host` 行读取全部别名并并发执行只读采集命令，输出 JSON 汇总（加机器不用改脚本）。

## 判定口径

- `0.0.0.0:x` / `*:x`：进程自身没限制，**不等于**公网可达——还要过 INPUT 链、DOCKER 链、云厂商安全组三层。
- `127.0.0.1:x`：只有本机与本机反代能到。
- **先看防火墙模型再答「装新服务会不会暴露」**：机群统一用 UFW，先 `ufw status verbose` 看 `Default: deny (incoming)`（白名单模型，只有 `ufw allow` 过的端口才通）还是 `Status: inactive`；未装 UFW 的旧机再看 `nft list ruleset` 的 input policy 是 `accept` 还是 `drop`。UFW inactive、或 policy accept + 黑名单集（fail2ban `f2b-table`、blocklist 整段 drop）的机器没有端口 allowlist，起任何 `*:80` 类监听即公网直通——台账里「这台机暴露面已收敛」可能只是「暂无监听者」，装上新服务那一刻口径就变（官方仓库装的 Caddy 自带 `:80` 占位欢迎页，此类机器上装完即外网 HTTP 200）。报暴露面时注明防火墙模型；要收暴露面须另建 allowlist，不能假设「没放行就不通」。
- 结论只接受实测：从**另一台机器**发起 TCP 握手成功才写 OPEN；失败写 closed/filtered 并注明探测发起位置与协议族。
- 改防火墙（放行/封 IP/开 UFW）不在本篇范围，走 `references/ufw-firewall.md`。

## 三层过滤逐层取证

1. **INPUT（宿主防火墙）**：先用 `ufw status verbose`（规则清单 + 默认策略）和 `ufw show raw`（实际落盘的 iptables 规则）。UFW 的规则都在 `ufw-*` 链里（`ufw-before-input` / `ufw-user-input` / `ufw-after-input` 尾部 DROP），所以 `iptables -S | grep -E 'DROP|REJECT'` 和 `iptables -S ufw-user-input` 仍要看；未用 UFW 的机器看 `iptables -S <自定义链>`。`-P INPUT ACCEPT` 不代表全开，DROP 往往在自定义链里。若装过面板/管理面板，还要展开它写入的自定义链（常见为放行清单、业务放行、尾部 DROP 三段）。
2. **DOCKER（容器发布）**：**UFW 管不到 Docker 发布端口**（走 nat + FORWARD，不进 `ufw-user-input`，`ufw status` 里没有也不代表外网不通），要单独查这一层。publish 到 `0.0.0.0` 的端口走 FORWARD + DNAT，某些面板/防火墙工具会写单独的 DOCKER 自定义链按端口 DROP。效果是公网不可达、`127.0.0.1` 与同机反代正常。所以 `docker ps` 显示 `0.0.0.0:8317->8317/tcp` 完全可能是假的，必须以外部握手为准（回环测试看不出差别，走不到 FORWARD）。
3. **上游安全组**：本机规则明确放行、外部却不通，就是厂商侧没放行。本机取不到证据，报告里写“需控制台确认”，不要猜成“已加固”。

## 探测方法本身的三个坑

- **先校准再下结论**：同一源机、同一时刻先打一个已知开放的端口（SSH 端口或 80/443）当对照组。全 `000`/全 closed 且对照组也不通 = 探测路径有问题（源机出站被限、协议族不对、地址写错），不是“端口都被防火墙挡了”。对照组通了，其余结果才有意义。
- **`bash /dev/tcp/[v6addr]/port` 对 IPv6 假阴性**：方括号形式在 bash 内建 TCP 里报 closed，目标其实 OPEN。v6 目标改用 Python socket 或 `nc -6`：

  ```python
  import socket
  s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM); s.settimeout(6)
  s.connect((host, port))   # 抛异常才算不通
  ```

- **本机打自己的公网 IP 走 loopback，连 INPUT 自定义链都能绕**：目标是自己时内核走 `lo`，源接口为 `lo`，源接口是 lo，会命中针对 lo 的放行规则，后面的全量 DROP 与 DOCKER 链根本轮不到。表现为一批容器端口（如历史案例 8317/18317/8380，均已下线）本机全报 OPEN、外部两点实测全 closed。本机的 `/dev/tcp`、`nc`、`curl --resolve` 三种写法都不可信，只有外部机实测算证据；发现自己已经据此下过结论时，明确点名「源接口是 lo 命中回环放行」这一条判据失效，不要只把结论悄悄改掉。

- **快速 refused 与超时的含义相反**：外部探测秒回 `Connection refused` 说明 SYN 已穿过防火墙到达 TCP 栈、只是无监听（内核回 RST）——应判「防火墙放行、端口无服务」，不是「被防火墙挡了」；真被 DROP 的表现是超时。改完 INPUT policy 就用这个差分做验收：放行端口 open/refused、未放行端口超时，一轮测全。

## 从日志证明「这台机器正在被扫」

用户问「开放端口会不会被探测」时别只答机制,拿日志出证据(只读采集):

```bash
# sshd:OpenSSH 9.x 把会话拆到 sshd-session 子进程,爆破行不再含 "Failed password"
journalctl -u ssh -u sshd --since -24h --no-pager | grep -cE 'Failed password'
journalctl -u ssh -u sshd --since -24h --no-pager | grep -cE 'Connection closed by authenticating user|Invalid user|Disconnected from'
# nginx:测绘/僵尸网络的路径与 UA(access.log 可能已轮转成 0 字节,用 zcat -f 覆盖 .1/.gz)
zcat -f /var/log/nginx/access.log.1 | awk '{print $7}' | grep -E '\.(env|git|php|asp|sql|ini|bak)|wp-|admin|actuator|\.\./' | sort | uniq -c | sort -rn | head
zcat -f /var/log/nginx/access.log.1 | awk -F'"' '{print $6}' | sort | uniq -c | sort -rn | head
```

- **`grep -c "Failed password"` 为 0 不等于没被爆破**:现代 sshd 对「连上就断」的探测只记 `Connection closed by authenticating user <user> <ip> [preauth]`,这类行既无 `Failed password` 也无 `from`。只按前一个口径统计会把高活动目标报成「没人扫」。
- **冷门端口同样被扫**:实测高位 SSH 端口在 24h 内被固定来源反复以 root 连入后 preauth 断开。面向全 IPv4 的测绘与僵尸网络不依赖目录,「改了端口就没人碰」是错的——这条结论要写进结论,别只当背景。

## 报告口径

- 分“对外 / 仅本机”两栏，不要混成一张端口表。
- 每个 OPEN 标探测来源（哪台机器发起、v4 还是 v6）。
- 端口开放 ≠ 可被利用：鉴权强度是另一个问题，没验过就别在结论里暗示。
- 远端 agent / 代理类服务的高位端口最常见：它们是唯一真的 bind `*` 的东西，其余监听默认应回落到 `127.0.0.1`。
