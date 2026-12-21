# 容器与应用集群排查（Docker & Compose Ops）

适用于运行 Docker 或已安装 1Panel 的受管 VPS，排查容器异常退出、资源异动与端口暴露风险。

## 1. 容器健康与端口映射扫描

```bash
ssh -F ~/.ssh/vps.config <alias> "
echo '=== 全部容器与端口绑定 ===' && docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
echo '=== 异常退出/循环重启容器 ===' && docker ps -a --filter 'status=restarting' --filter 'status=exited' --format '{{.Names}}: {{.Status}}'
"
```

## 2. 容器瞬时资源消耗与泄漏比对

```bash
ssh -F ~/.ssh/vps.config <alias> \
  "docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.NetIO}}'"
```

**按进程名归组内存前先做容器归属判定**：宿主 `ps aux | grep <名字>` 会跨容器串味——容器进程在宿主 ps 里以镜像内 UID 回显（`monitor+`、`nobody`、`systemd+` 等），同一 grep 会同时捞到分属不同容器的同名/子串进程。回答「某服务占多少内存」：① 容器级以 `docker stats --no-stream` 为准；② 单个进程归属用 `cat /proc/<PID>/cgroup` 取容器 ID（`docker-<id>.scope`），再 `docker ps --no-trunc` 对表容器名；③ cgroup 是 `system.slice/<svc>.service` 的进程是宿主直跑的 systemd 服务，单独按 RSS 计、别算进任何容器。

## 3. 崩溃日志取证与安全自查

1. **受控日志提取**（强制加 `--tail` 限制行数，严禁无上限全量输出撑爆上下文）：
   ```bash
   ssh -F ~/.ssh/vps.config <alias> "docker logs --tail 50 <container_name>"
   ```
2. **单容器平滑重启**：
   ```bash
   ssh -F ~/.ssh/vps.config <alias> "docker restart <container_name>"
   ```
3. **监听暴露面自查**：核对 `docker ps` 输出中的 `Ports` 列，确认仅需本机反代或内网访问的管理后台/未鉴权 API 绑定在 `127.0.0.1:<port>` 而非 `0.0.0.0:<port>`（注意 Docker 端口映射会直接写入 nat 表绕过常规 ufw 规则）。

## 4. 容器 healthy 但宿主侧端口 hang（DNAT 有、filter 链无 ACCEPT）

三项同时成立才是这个病，缺一项就换方向查：

1. `docker ps` 是 `Up ... (healthy)`，且健康检查命令在容器内自己跑得通；
2. 容器内打自己的容器 IP 或 `127.0.0.1` 秒回（HTTP 404 也算回，只要有响应体）：
   `docker exec <c> wget -qO- http://127.0.0.1:<port>/health`；
3. 宿主上 `curl 127.0.0.1:<映射端口>` 与 `curl <容器IP>:<port>` 都是 **TCP 连得上、一个字节不回**——`curl -w` 里 `conn=` 有值而 `ttfb=0`、`total` 走满超时、`http=000`。

判定：包在宿主网络栈被丢，不是应用慢、更不是容器死。查三条：

```bash
iptables -t nat -S DOCKER | grep <port>      # 应有 DNAT --to-destination <容器IP>:<port>
iptables -S DOCKER                           # 应有 -d <容器IP> -p tcp --dport <port> -j ACCEPT
iptables -S | grep -E '^-P FORWARD|DROP'     # -P FORWARD DROP + 自定义链全 DROP 时，缺 ACCEPT 必丢
```

DNAT 在、ACCEPT 不在 = 重启或主机防火墙重载后 docker 的放行规则没重建（1Panel 的 `1PANEL_BASIC_AFTER -p tcp -j DROP` 一类自定义链会把剩余流量一并吃掉）。包被 DNAT 改了目的地、又在 FORWARD 被丢，客户端看到的是 SYN 无应答的 hang，而不是 RST——所以它长得像“服务卡死”，实际服务没收到请求。

处理顺序：`systemctl restart docker`（重建 DOCKER 链，会短暂中断全部容器），或按现有 NAT 记录补一条对应 ACCEPT；**`docker restart <container>` 无效**，规则在宿主机上。

推论（排查顺序上很值钱）：容器“健康”只能证明进程活着，不能证明可达。判活要用**容器内自测 + 宿主侧实测**两条独立证据；只有宿主侧 curl 通，才算真的对外可用。
