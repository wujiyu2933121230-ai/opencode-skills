# Docker 管理与排查（Docker & Compose）

运行 Docker 的受管 VPS 上：安装/修复、日常操作、容器健康与端口扫描、资源归属、崩溃取证、容器网络连通规则、端口暴露自查、镜像事实与装前预检、磁盘清理。

## When to Use

- 安装 / 修复 Docker Engine 与 Compose；运行、停止、重启、查看容器与日志
- 排查容器异常退出、循环重启、资源异动、容器间不通、宿主端口 hang
- 端口暴露自查、磁盘清理、镜像选型（`scripts/image-facts.py`）与「这台机器能不能跑」预检

## 1. 安装 / 修复（Debian / Ubuntu）

```bash
curl -fsSL https://get.docker.com -o /tmp/get-docker.sh && sh /tmp/get-docker.sh
systemctl enable --now docker
docker --version && docker compose version
```

- 官方脚本会补全缺失依赖、添加 Docker apt 源，重跑也能修复半装状态。
- 检查 daemon：`systemctl is-active docker`；未运行时看 `journalctl -u docker -n 50 --no-pager`。

## 2. 日常操作（速查）

| 任务 | 命令 |
| --- | --- |
| 全部容器 | `docker ps -a` |
| 日志（强制带 `--tail`，严禁无上限全量输出撑爆上下文） | `docker logs --tail 50 -f NAME` |
| 进容器 | `docker exec -it NAME /bin/sh` |
| 重启单个容器 | `docker restart NAME` |
| 资源快照 | `docker stats --no-stream` |
| 详情 / 退出原因 | `docker inspect NAME` / `docker inspect --format '{{.State.ExitCode}} {{.State.OOMKilled}}' NAME` |
| Compose | `docker compose up -d` / `down` / `ps` / `logs --tail 50` / `config -q` |
| 磁盘占用 | `docker system df -v` |
| 清理（安全档） | `docker image prune && docker container prune` |

```bash
# 发布端口默认只绑回环，对外统一由反代 + 鉴权接管
docker run -d --name web -p 127.0.0.1:18080:80 --restart unless-stopped nginx
docker cp NAME:/path/file ./local          # 从容器拷出
docker cp ./file NAME:/path/               # 拷进容器
```

## 3. 容器健康与端口映射扫描

```bash
ssh -F ~/.ssh/vps.config <alias> "
echo '=== 全部容器与端口绑定 ===' && docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
echo '=== 异常退出/循环重启容器 ===' && docker ps -a --filter 'status=restarting' --filter 'status=exited' --format '{{.Names}}: {{.Status}}'
"
```

## 4. 容器瞬时资源消耗与泄漏比对

```bash
ssh -F ~/.ssh/vps.config <alias> \
  "docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.NetIO}}'"
```

**按进程名归组内存前先做容器归属判定**：宿主 `ps aux | grep <名字>` 会跨容器串味——容器进程在宿主 ps 里以镜像内 UID 回显（`monitor+`、`nobody`、`systemd+` 等），同一 grep 会同时捞到分属不同容器的同名/子串进程。回答「某服务占多少内存」：① 容器级以 `docker stats --no-stream` 为准；② 单个进程归属用 `cat /proc/<PID>/cgroup` 取容器 ID（`docker-<id>.scope`），再 `docker ps --no-trunc` 对表容器名；③ cgroup 是 `system.slice/<svc>.service` 的进程是宿主直跑的 systemd 服务，单独按 RSS 计、别算进任何容器。

## 5. 崩溃取证与端口暴露自查

1. `docker logs --tail 50 <container>`（受控行数）。
2. 单容器平滑重启：`docker restart <container>`。
3. **监听暴露面自查**：核对 `docker ps` 的 `Ports` 列，确认只需本机反代或内网访问的管理后台/未鉴权 API 绑定在 `127.0.0.1:<port>` 而非 `0.0.0.0:<port>`（Docker 端口映射直接写 nat 表，绕过常规 ufw 规则）。

## 6. 容器网络连通规则

```bash
# 每个容器在哪些网络、什么 IP
docker inspect NAME --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}={{$v.IPAddress}} {{end}}'

# 客户端容器能否按容器名解析目标（用户自定义网络有内嵌 DNS）
docker exec CLIENT getent hosts TARGET

# 镜像里没有任何客户端二进制时的裸 TCP 检查
docker exec CLIENT bash -c "timeout 3 bash -c 'echo > /dev/tcp/TARGET/3306' && echo 可达 || echo 不可达"
```

- **宿主/容器里的 `127.0.0.1` 指它自己**。目标以 `-p 127.0.0.1:3306:3306` 发布时只有宿主回环可达，别的容器连不上，`172.17.0.1`/网桥网关的招也没用——发布端口根本没绑在那。给客户端用**目标的容器名**（共享自定义网络由 Docker DNS 解析）或 `docker network inspect` 里的网桥 IP。
- **从宿主 `docker run --rm IMAGE client 127.0.0.1:PORT` 同样失败**：一次性容器有自己的回环。确实要宿主回环语义时加 `--network host`。
- 容器名重建后仍在，网桥 IP 会变——要长期保留的连接串（DB 客户端、应用配置）一律写容器名。
- 发布端口保持只绑回环（`127.0.0.1:HOSTPORT:CONTAINERPORT`），访问控制放在前面的反代/鉴权，不放在 DB 端口上。

**删掉 compose 项目后残留的 `<project>_default` 网络**：`docker rm` 只删容器，compose 建的网络还在，别的栈常以 `external` 加入。之后 `docker network rm` 报 `has active endpoints`，而引用它的栈下次 `up` 会因 external 网络缺失失败。按此顺序清理，别删仍被 live compose 文件期望的网络：

```bash
docker network inspect <proj>_default --format '{{len .Containers}} containers'  # 谁挂着
cp /opt/other/docker-compose.yml /opt/other/docker-compose.yml.bak
grep -n 'external' -A2 /opt/other/docker-compose.yml        # external: true = 引用，不归它所有
# 删掉 services.<svc>.networks 里那条引用和对应的 networks: 块
docker compose -f /opt/other/docker-compose.yml config -q   # 必须先通过
docker network disconnect <proj>_default <container>
docker network rm <proj>_default
```

同一 compose 文件自己**定义**的网络（无 `external: true`）归它所有，`docker compose down` 会删，不要手改。

## 7. 容器 healthy 但宿主侧端口 hang（DNAT 有、filter 链无 ACCEPT）

三项同时成立才是这个病，缺一项就换方向查：

1. `docker ps` 是 `Up ... (healthy)`，且健康检查命令在容器内自己跑得通；
2. 容器内打自己的容器 IP 或 `127.0.0.1` 秒回（HTTP 404 也算回，只要有响应体）：`docker exec <c> wget -qO- http://127.0.0.1:<port>/health`；
3. 宿主上 `curl 127.0.0.1:<映射端口>` 与 `curl <容器IP>:<port>` 都是 **TCP 连得上、一个字节不回**——`curl -w` 里 `conn=` 有值而 `ttfb=0`、`total` 走满超时、`http=000`。

判定：包在宿主网络栈被丢，不是应用慢、更不是容器死。查三条：

```bash
iptables -t nat -S DOCKER | grep <port>      # 应有 DNAT --to-destination <容器IP>:<port>
iptables -S DOCKER                           # 应有 -d <容器IP> -p tcp --dport <port> -j ACCEPT
iptables -S | grep -E '^-P FORWARD|DROP'     # -P FORWARD DROP + 自定义链全 DROP 时，缺 ACCEPT 必丢
```

DNAT 在、ACCEPT 不在 = 重启或主机防火墙重载后 docker 的放行规则没重建（面板/防火墙写入的自定义链可能在 FORWARD 尾部 `DROP`，把剩余流量一并吃掉）。包被 DNAT 改了目的地、又在 FORWARD 被丢，客户端看到的是 SYN 无应答的 hang，而不是 RST——长得像「服务卡死」，实际服务没收到请求。

处理顺序：`systemctl restart docker`（重建 DOCKER 链，会短暂中断全部容器），或按现有 NAT 记录补一条对应 ACCEPT；**`docker restart <container>` 无效**，规则在宿主机上。

推论：容器「健康」只能证明进程活着，不能证明可达。判活要用**容器内自测 + 宿主侧实测**两条独立证据；只有宿主侧 curl 通，才算真的对外可用。

## 8. 镜像事实与装前预检

变体标签（`:slim`、`:latest`、`-cuda`）改的是**装了什么**而不只是大小，registry 不拉镜像就知道答案。`docker manifest inspect` 打出来的多架构 blob 实际没法读；用 `scripts/image-facts.py`（匿名 pull token → image index → platform manifest → config blob）拿三个决定部署的事实：

```bash
python3 scripts/image-facts.py ghcr.io/vectorize-io/hindsight:1.2.1-slim
# compressed: 524 MB (20 layers) | exposed: 8888/tcp, 9999/tcp
```

- **Compressed size** — 不用拉镜像就能判断这个变体是不是真的更小。
- **ExposedPorts** — 判断变体是否还带第二个服务（web UI、控制面）或只剩 API。
- **Baked ENV** — 容器启动时的默认值，包括决定某个发布端口到底会不会监听的 `ENABLE_*` 开关。

然后读该标签对应的 Dockerfile 再承诺功能可用：build args（`INCLUDE_LOCAL_MODELS=true/false`）和包选项决定有哪些运行时；缺运行时的变体在**启动时**失败而不是配置时——纸上配置校验通过证明不了什么，要靠真正启动容器验证。

### Host-fit 预检（回答「这台机器能不能跑」之前）

Registry 事实和厂商的 RAM 表回答的不是「这台机器跑不跑得动」。一次批量探完宿主，再把镜像声明的需求映射上去：

```bash
uname -m; nproc; free -h                  # 架构 + 核数 + 真实余量（不是总量）
df -h / /var/lib/docker                   # 完整版 ~9 GB vs slim ~0.5 GB，只在空间紧时是关键
docker version --format '{{.Server.Version}}'
ss -ltnp | grep -E ':(8888|9999)\b'       # 该标签暴露的每个端口
```

- **宿主端口从 `ss` 挑，不从文档抄**：长期运行的机器上镜像默认端口常被无关栈占着（Jupyter 习惯占 8888）。先定映射（通常 `-p 127.0.0.1:18888:8888`）再写 run 命令，对外前保持只绑回环。
- **`slim`/`minimal` 标签等于承诺要自己补上被删掉的东西**：把标签翻译成外部服务清单，逐项对宿主核；能不能用取决于宿主的 provider，与镜像大小无关。
- **导出的 key 不等于能用的凭据**：先用最便宜的真实调用（curl 一次短 embedding 或 chat completion）探一下——401 会把「配一下就行」变成死路，拉完才发现白拉。
- **OpenAI 兼容网关不等于自动提供 embedding/rerank**：`curl -s /v1/models | jq -r '.data[].id'` 找 `embed|rerank`；纯 chat 路由器两个都没有。
- **区分硬依赖和有兜底的阶段**：先读该阶段的 provider 列表——有无模型选项（如 rank fusion 这类纯算法）就能降级启动；没有的必须首次启动前配齐。回答要说清属于哪种，不给一个光秃秃的「能/不能」。

## 9. 磁盘占用与清理

```bash
docker system df                       # 汇总
docker system df -v                    # 明细

# 定向清理（安全）
docker container prune                 # 已停止容器
docker image prune                     # 悬空镜像
docker volume prune                    # 未用卷
docker network prune                   # 未用网络

# 激进清理（必须先征得用户同意）
docker system prune                    # 容器 + 镜像 + 网络
docker system prune -a                 # 再加未用镜像
docker system prune -a --volumes       # 全部 —— 含具名卷
```

**警告**：未经用户确认绝不跑 `docker system prune -a --volumes`，会删掉可能存有重要数据的具名卷。

## 10. 常见坑

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| 容器立刻退出 | 主进程结束或崩溃 | `docker logs NAME`；`docker run -it --entrypoint /bin/sh IMAGE` |
| `port is already allocated` | 端口被别的进程占 | 定映射**前**先 `ss -ltnp`（镜像默认端口常被占）；`docker ps` / `lsof -i :PORT` 找占用者，换宿主端口 |
| `no space left on device` | Docker 盘满 | `docker system df` 后定向 prune |
| 连不上容器 | 应用在容器内绑了 127.0.0.1 | 应用须绑 `0.0.0.0`，检查 `-p` |
| 卷上 Permission denied | 宿主与容器 UID/GID 不一致 | `--user $(id -u):$(id -g)` 或改权限 |
| compose 服务互相解析不到 | 网络不对或服务名写错 | 服务名即主机名，`docker compose config` |
| 容器删了 `docker network rm` 仍报 has active endpoints | 别的 compose 栈以 `external` 引用该网络 | 从那个栈的 compose 去掉 external 引用 → `docker compose config -q` → `disconnect` → `network rm` |
| 容器连不上另一个容器的发布端口 | 客户端用了 `127.0.0.1`（自己），或端口只发布到宿主 127.0.0.1 | 用目标容器名/网桥 IP；`docker exec CLIENT getent hosts TARGET` 验证 |
| 容器内 DB 客户端连 MySQL 8.4+ 认证失败 | `mysql_native_password` 已移除，只剩 `caching_sha2_password` | 升级客户端驱动或换支持它的客户端，不要试图降级插件 |
| 启动后因缺某运行时 import 报错 | 该变体没装那个 extra（`INCLUDE_LOCAL_MODELS=false`、无 `local-onnx` 等） | 先用 `scripts/image-facts.py` 看 build args 与 config blob；换装了该运行时的变体或自建镜像，别当配置问题调 |
| 镜像太大 / 构建缓存不命中 | 无多阶段构建、无 `.dockerignore`、层顺序错 | 多阶段构建、加 `.dockerignore`、依赖层放源码层之前 |

## 11. 验证

- **容器起来了吗** → `docker ps`（状态 `Up`）
- **日志干净吗** → `docker logs --tail 20 NAME`（无报错）
- **端口通吗** → `curl -s http://127.0.0.1:PORT` 或 `docker port NAME`；对外端口要宿主侧实测
- **compose 栈健康吗** → `docker compose ps`（全部 running / healthy）
- **盘释放了吗** → `docker system df` 前后对比
