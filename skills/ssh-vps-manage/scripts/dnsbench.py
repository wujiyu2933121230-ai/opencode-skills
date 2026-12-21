#!/usr/bin/env python3
"""DNS over TLS 基准测试：复用同一条连接测握手与稳态查询延迟。

用法: python3 dnsbench.py [轮数, 默认 20]
输出: 按稳态中位延迟排序的表格 + 可直接粘贴的 resolved.conf DNS= 行

为什么不用 dig 逐次测: 每次新建 TLS 连接会把握手（含客户端 CA 库加载约 30ms）
算进结果，排序被常数淹没。这里一条连接连发 N 次，测的是 resolved 实际会遇到的稳态。

注意: 目标列表按需改。跨城/跨洲机器上把本城有 anycast 节点的那家留作对照，
否则会得出「全都 10ms+」的错误结论。
"""
import socket
import ssl
import struct
import sys
import time
import random
import statistics

ROUNDS = int(sys.argv[1]) if len(sys.argv) > 1 else 20

# (名称, IP, DoT 主机名) —— 按机器所在地区增删，务必保留一条已知同城的对照
TARGETS = [
    ("Quad9", "9.9.9.9", "dns.quad9.net"),
    ("Quad9-v6", "2620:fe::fe", "dns.quad9.net"),
    ("Cloudflare", "1.1.1.1", "cloudflare-dns.com"),
    ("Cloudflare-v6", "2606:4700:4700::1111", "cloudflare-dns.com"),
    ("Google", "8.8.8.8", "dns.google"),
    ("Google-v6", "2001:4860:4860::8888", "dns.google"),
    ("OpenDNS", "208.67.222.222", "dns.opendns.com"),
    ("AdGuard", "94.140.14.140", "dns.adguard-dns.com"),
    ("AliDNS", "223.5.5.5", "dns.alidns.com"),
]

POPULAR = ["example.com", "github.com", "cloudflare.com", "google.com",
           "wikipedia.org", "debian.org", "docker.com", "pypi.org"]


def build_query(qname: str, qid: int) -> bytes:
    header = struct.pack("!HHHHHH", qid, 0x0100, 1, 0, 0, 0)  # RD
    body = b"".join(bytes([len(p)]) + p.encode() for p in qname.split(".")) + b"\x00"
    return header + body + struct.pack("!HH", 1, 1)


def recv_exact(sock, n: int) -> bytes:
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("closed")
        buf += chunk
    return buf


def one_target(name, ip, sni):
    res = {"name": name, "ip": ip, "sni": sni, "ok": False}
    try:
        t0 = time.perf_counter()
        raw = socket.create_connection((ip, 853), timeout=5)
        t1 = time.perf_counter()
        ctx = ssl.create_default_context()
        sock = ctx.wrap_socket(raw, server_hostname=sni)
        t2 = time.perf_counter()
        res["connect_ms"] = (t1 - t0) * 1000
        res["handshake_ms"] = (t2 - t1) * 1000

        # 混入随机域名，强制走一次上游未命中的路径
        names = POPULAR + [f"{''.join(random.choices('abcdefghijk', k=10))}-probe.com" for _ in range(2)]
        lat, bad = [], 0
        for i in range(ROUNDS):
            qname = names[i % len(names)]
            q = build_query(qname, random.randrange(0xFFFF))
            t = time.perf_counter()
            sock.sendall(struct.pack("!H", len(q)) + q)
            msg = recv_exact(sock, struct.unpack("!H", recv_exact(sock, 2))[0])
            dt = (time.perf_counter() - t) * 1000
            rcode = msg[3] & 0x0F
            ancount = struct.unpack("!H", msg[6:8])[0]
            if rcode not in (0, 3) or (rcode == 0 and ancount == 0):
                bad += 1
            else:
                lat.append(dt)
        sock.close()
        if not lat:
            res["err"] = "no valid answer"
            return res
        res.update(ok=True, bad=bad, min=min(lat), p50=statistics.median(lat),
                   p95=sorted(lat)[max(0, int(len(lat) * 0.95) - 1)], max=max(lat))
    except Exception as e:  # noqa: BLE001
        res["err"] = f"{type(e).__name__}: {e}"
    return res


def main():
    print(f"每个目标 {ROUNDS} 次查询（DoT 复用同一连接，含 2 个随机域名的冷查询）\n")
    rows = [one_target(*t) for t in TARGETS]
    rows.sort(key=lambda r: (not r["ok"], r.get("p50", 9e9)))
    print(f"{'上游':<15}{'IP':<24}{'连接':>8}{'握手':>9}{'最小':>8}{'中位':>8}{'p95':>8}{'失败':>6}")
    print("-" * 88)
    for r in rows:
        if r["ok"]:
            print(f"{r['name']:<15}{r['ip']:<24}{r['connect_ms']:>7.1f}ms{r['handshake_ms']:>8.1f}ms"
                  f"{r['min']:>7.1f}ms{r['p50']:>7.1f}ms{r['p95']:>7.1f}ms{r['bad']:>6}")
        else:
            print(f"{r['name']:<15}{r['ip']:<24}  失败  {r.get('err', '')}")
    good = [r for r in rows if r["ok"]]
    if good:
        line = " ".join(f"{r['ip']}#{r['sni']}" for r in good)
        print("\n按中位排序的 DNS= 行（只取前 4 条、交叉错开供应商再落盘）：")
        print(f"DNS={line}")
        print(f"\n最快: {good[0]['name']} ({good[0]['ip']}) 中位 {good[0]['p50']:.1f}ms")


if __name__ == "__main__":
    main()
