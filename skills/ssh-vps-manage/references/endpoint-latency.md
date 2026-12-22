# 单点 HTTPS 延迟实测与边缘节点（colo）判定

用户问「这个站/这个 API 在我这边快不快」「能不能直连」时，用这套。比 ping 准：ping 只能测 ICMP，很多 CDN 不回 ICMP。

## When to Use

- 用户问「这个站/这个 API 在我这边快不快」「哪个入口快」「能不能直连」，需要分段测 DNS/TCP/TLS/TTFT 延迟
- 判断 Cloudflare `cf-ray` 边缘位置、优选 IP、横比多入口/多网关或测推理 TTFT
- 不适用：服务本机是否健康、端口是否真的对外开放——看 `references/host-health-check.md` 与 `references/exposure-audit.md`

## 一条命令搞定（curl 自带分段时间）

```bash
curl -so /dev/null -m 15 \
  -w '%{time_namelookup} %{time_connect} %{time_appconnect} %{time_total} %{http_code}\n' \
  https://example.com/some/path \
| awk '{printf "dns=%.1fms connect=%.1fms tls=%.1fms total=%.1fms code=%s\n", $1*1000, $2*1000, $3*1000, $4*1000, $5}'
```

- **curl 没有毫秒单位**，`%{time_*}` 只能输出秒（带小数）。用户要毫秒时乘 1000 转，不要改 `-w` 找不存在的格式串。
- 连测 5 次看抖动：TLS 会话复用会让第二次以后偏快，单次读数会误导：
  ```bash
  for i in 1 2 3 4 5; do curl -so /dev/null -m 15 \
    -w '%{time_connect} %{time_appconnect} %{time_total} %{http_code}\n' https://example.com \
  | awk '{printf "connect=%.1fms tls=%.1fms total=%.1fms code=%s\n", $1*1000, $2*1000, $3*1000, $4}'; done
  ```
- **Windows 客户端**没有 `/dev/null`，`-o /dev/null` 会报 `curl: (23) client returned ERROR on write`；换 `-o NUL`。报了 (23) 时上面的时间数字仍然有效（只是 body 没写出去），不要因此重跑。

## 判读（哪一段慢就是哪一段的事）

| 字段 | 含义 | 参考阈值 |
|---|---|---|
| `time_namelookup` | DNS。>50ms 或解析到异常 IP → 查污染 / 换解析器 | 国内正常 10–30ms |
| `time_connect` | **TCP 到手前边缘的 RTT**，最能说明“落到哪个边缘” | 同城 1–5ms，HK 40–60ms，SG 60–80ms，美西 150–200ms |
| `time_appconnect - time_connect` | TLS 握手，约等于额外 1 个 RTT；>500ms 基本是丢包重传 | 应 ≈ 1×RTT |
| `time_total - time_appconnect` | 服务端首字节 | 排除前两项后仍大 → 后端/上游慢 |

判据：`connect` 一栏就能区分“线路烂”和“边缘挑错了”。国内到 Cloudflare 共享 IP 的常见画像：`connect` 200–300ms 说明落到了远端边缘（美西/欧洲），不是国内出口的锅。

## Cloudflare 边缘归属（cf-ray）

```bash
curl -sI https://example.com | grep -i cf-ray
# cf-ray: a58c1b0a8a9bdbcf-HKG   ← 最后一段就是 colo：HKG / SIN / NRT / LAX / MCI
```

- 只看最后一个 `-` 后的三段代码，HKG/SIN 与 LAX/MCI 的 `connect` 差一个量级。
- 从亚洲机（HK / SG）打同一个域名，可以判断“这个站亚洲方向有没有就近边缘”：香港机回 `-HKG` 且 total 40–50ms 就说明有。

## 优选 IP：用 `--resolve` 逐个试边缘

Cloudflare 免费版**任意 anycast IP 都能服务任意 proxied 域名**（按 SNI + Host 路由），所以可以直接拿别的 IP 段试到更近的边缘，不需要改 DNS：

```bash
for ip in 104.16.0.1 104.17.0.1 104.18.0.1 104.19.0.1 172.64.0.1 172.65.0.1; do
  out=$(curl -so /dev/null -m 8 -w '%{time_connect} %{time_appconnect} %{http_code}' \
    --resolve example.com:443:$ip https://example.com/)
  echo "$ip -> $out"
done
```

- 只有 `code=200` 且返回内容正确的 IP 才算候选；部分段可能完全不回（`code=000`）。
- 挑 `connect` 最小的写 hosts 长期固定是可行的，但**必须隔段时间重测**：anycast 路由会变，钉死的 IP 可能反而变差。用户环境更适合“自建中转”，hosts 钉 IP 只作临时手段。

## 不要越界断言

不在墙内就**不能**断言“能不能直连 / 有没有被墙”。能说的是：解析结果、托管方（Cloudflare / 自有 IP）、`cf-ray` 落到哪个边缘、共享 IP 在国内的已知特性（能通但 QoS 抖动），然后把实测命令交给用户在自己机器上跑，让数字说话。

## 中转 vs 直连的取舍

- 优化线路（9929 / CN2GIA / 三网优化）只优化「国内 → 你的 VPS」这一段；VPS → 目标站仍是公网，但 VPS 若与目标同区（如 LA 机 ↔ Cloudflare LA）这段几乎为零。
- 延迟：LA 优化线路 150–200ms、HK 30–60ms；但 HK 小鸡易被 QoS，长连接（SSE/流式）反而更疼。**长连接优先选稳定而非最低延迟。**

## 多入口横比与真实推理延迟（TTFT）

对比「同一服务的多个入口」或「多台网关」时，在分段延迟之外再取三个口径：

- **纯链路测试不需要有效 key**：对 API 网关的 `/v1/models` 发无 key 请求，401 响应也已完成 DNS+TCP+TLS+首字节，`%{time_*}` 全部有效。给用户带走的测试命令可以不带 key，省去发凭据这一步。
- **真·连接复用是一条 curl 挂多个同域 URL**：`curl -o /dev/null URL URL URL -w '...'` 复用同一条连接，第 2/3 次 `time_connect` 应≈0；分 5 次独立调 curl 只省 TLS 会话恢复的计算，TCP 每次都重建。agent 长会话吃的是前者口径。
- **网关横比的结论指标是推理 TTFT，不是链路延迟**：链路只覆盖「客户端→网关」，各网关到上游还各有一跳。用流式请求测首字：
  ```bash
  curl -sN -o /dev/null -m 120 <base>/v1/chat/completions \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
    -d '{"model":"<id>","messages":[{"role":"user","content":"hi"}],"stream":true,"max_tokens":150}' \
    -w 'ttfb=%{time_starttransfer}s total=%{time_total}s code=%{http_code}\n'
  ```
  SSE 下 `time_starttransfer`≈首字延迟；两侧必须选**同一上游模型**才可比（各网关对外的模型名可能不同，先对齐到同一上游 id 再发）。`total−ttfb`≈纯出词时间。
- **给用户本地跑的脚本，key 嵌进脚本、整文件交付**（MEDIA 卡片），不要在聊天正文里贴 key；跑完让用户把输出贴回来出对比分析。
- **源站直连域名 ≠ 日常体验口径**：直连域名走源站普通线路时，测出的数字只代表这一条路；日常国内访问以优化线路中转入口为准，报告里分列两个口径。
