# VPS 回程线路测试

## 工具：nexttrace

### 安装（每台目标机器执行一次）
```bash
ssh -F ~/.ssh/vps.config <alias> "
curl -sL https://github.com/nxtrace/NTrace-core/releases/latest/download/nexttrace_linux_amd64 \
  -o /usr/local/bin/nexttrace && chmod +x /usr/local/bin/nexttrace && echo OK"
```
并行对所有机器安装，timeout 60s。v6-only 机器 curl GitHub releases 会失败（objects.githubusercontent.com 无 AAAA，连接被拒）：在本机下载后 `scp -F ~/.ssh/vps.config nexttrace_linux_amd64 <alias>:/usr/local/bin/nexttrace` 推过去再 `chmod +x`。

### 跑三网回程
```bash
ssh -F ~/.ssh/vps.config <alias> "
echo '=== 电信 ===' && nexttrace --no-rdns -q 1 219.141.136.12 2>/dev/null | tail -20
echo '=== 联通 ===' && nexttrace --no-rdns -q 1 210.22.97.1   2>/dev/null | tail -20
echo '=== 移动 ===' && nexttrace --no-rdns -q 1 211.136.112.200 2>/dev/null | tail -20
"
```
timeout 120s；三网目标 IP：
- 电信：219.141.136.12（北京）
- 联通：210.22.97.1（上海）
- 移动：211.136.112.200（上海）

### 解读输出

| 关键词 | 含义 |
|--------|------|
| AS9929 / CUII | 联通 9929 优质线路 |
| AS4837 / CU169 | 联通 163 普通线路 |
| CMI / CMIN2 / AS58453/58807 | 移动 CMI 国际线路（直连，优质）|
| AS4809 / CN2 | 电信 CN2 优质线路 |
| AS4134 / ChinaTelecom | 电信 163 普通线路 |
| AS10099 / CUG | 联通国际出口（看后续走 9929 还是 4837）|
| Arelion/Tata/HE/NTT/Lumen | 第三方国际中转，普通线路 |

### 常见现象
- `Maximum Hops Reached` / 全 `*`：目标运营商屏蔽了 ICMP，不代表不通，只是 trace 看不到
- 电信回程经常无响应，即使机器名含 CN2GIA，也不能仅凭 trace 全 `*` 否定线路
- 去程（国内→VPS）本地无国内机器无法直接测，需用 itdog.cn 等在线工具

## 测试维度与判读（迁移换机场景）

- **目标协议族匹配机器出向**：v6-only 机器对任何 v4 目标一律 OSError/超时（无 v4 出口，属正常而非故障），回程只能用 v6 目标测；带 v4 NAT 出口的 v6-only 套餐机器则 v4/v6 分开各测一套。
- **「出口质量」与「国内回程」是两个维度**：代理节点的日常流量是「客户端入向 + 节点到海外目标」，出口质量用海外锚点（Cloudflare/GCP 双栈 2-3ms 即优）测；三网回程只影响节点直连国内目标的场景，别拿国内时延否定一台海外入口节点。GitHub 从 HK ~200ms 属正常（无 HK PoP，绕美西），且此类流量常被分流规则送落地节点，不构成劣化证据。
- **运营商骨干 DNS 的 53 端口拒绝外部 TCP，tcping 不可靠**；电信目标屏蔽 ICMP 致 trace 全 `*` 时用 `nexttrace --tcp --port 443` 或海外锚点时延替代。
- **同上游判据（换机/迁移最快的线路结论）**：对比新旧机出向首个公网跳的 AS/网关，一致（如同为 NTT HK `2001:218:...`）即线路同源等价，出口质量不因迁移退步，无需逐项重测三网。注意首跳 IP 地理库可能误标（NAT 网关标成别国大城市但时延 <3ms），以 AS 号与时延为准。
- **国内入向视角本机测不了**：check-host.net API 仅支持 v4 目标（v6 裸地址或带端口一律 `invalid_url`）；v6-only 入口节点的国内入向质量留给节点建成后用户实测，DNS 秒级回滚兜底。
- 双栈 TCP 握手时延对比直接跑 `python3 scripts/tcp-latency.py`（内置 CF/GCP 双栈锚点，可追加自定义 `host:port` 参数）。

## 结果记录

每次批量测完后写入 `/root/vps-routes.md`，格式：
```
# VPS 回程线路报告
测试时间：YYYY-MM-DD

## <别名> (<IP>) — <位置>
| 运营商 | 线路 | 延迟 |
|--------|------|------|
| 电信   | CN2GIA ~Xms | |
| 联通   | 9929 ~Xms   | |
| 移动   | CMI ~Xms    | |
备注：...

## 综合评估
| VPS | 位置 | 电信 | 联通 | 移动 | 综合 |
...
```
