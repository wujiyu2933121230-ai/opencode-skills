#!/usr/bin/env python3
"""TCP 握手时延对比（迁移换机线路基线）。
用法:
  python3 tcp-latency.py                       # 内置 CF/GCP 双栈锚点
  python3 tcp-latency.py 203.0.113.4:443 [::1]:80  # 追加自定义目标
纯 stdlib，目标机有 python3 即可跑。"""
import socket
import sys
import time

BUILTIN = [
    ("CF-v4", "1.1.1.1", 443),
    ("CF-v6", "2606:4700:4700::1111", 443),
    ("GCP-v4", "8.8.8.8", 443),
    ("GCP-v6", "2001:4860:4860::8888", 443),
]


def parse(spec):
    host, port = spec.rsplit(":", 1)
    return host.strip("[]"), int(port)


targets = list(BUILTIN)
for arg in sys.argv[1:]:
    try:
        targets.append(("自定义", *parse(arg)))
    except ValueError:
        sys.exit(f"目标格式应为 host:port（v6 可带方括号）: {arg}")

for label, host, port in targets:
    lat = []
    for _ in range(3):
        try:
            t = time.time()
            s = socket.create_connection((host, port), timeout=5)
            s.close()
            lat.append(f"{(time.time() - t) * 1000:.0f}ms")
        except Exception as e:
            lat.append(type(e).__name__[:12])
            time.sleep(0.3)
    print(f"{label:8} {host}:{port} -> {', '.join(lat)}")
