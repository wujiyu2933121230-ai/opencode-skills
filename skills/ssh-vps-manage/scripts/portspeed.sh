#!/usr/bin/env bash
# portspeed.sh —— 实测一台机的端口带宽：单流 100MB + 多 POP 并发
# 用法: bash portspeed.sh ["pop列表"] [-4|-6] [每POP流数]
#   bash portspeed.sh "lax sfo sea"        # 默认 -4，每 POP 4 流
#   bash portspeed.sh "hkg sin tok" -4 3
# 判读: 多 POP 多流不超单流 ⇒ 瓶颈在本机端口，单流值就是这个口的量级。
# 注意: 不要对 speed.cloudflare.com 做并发冲刺，连续几轮后它会 403 且 body 只有 0。
POPS=${1:-"lax sfo sea"}
FAM=${2:--4}
PER=${3:-4}

first=$(printf '%s' "$POPS" | awk '{print $1}')
url_first="https://${first}.download.datapacket.com/100mb.bin"
single=$(curl "$FAM" -s -o /dev/null --max-time 15 \
    -w '%{http_code} %{size_download} %{speed_download}' "$url_first")

list=$(for p in $POPS; do for _ in $(seq "$PER"); do echo "$p"; done; done)
n=$(printf '%s\n' "$list" | wc -l)

t0=$(date +%s%N)
tot=$(printf '%s\n' "$list" \
    | xargs -P"$n" -I@ curl "$FAM" -s -o /dev/null --max-time 6 -w '%{size_download}\n' \
        "https://@.download.datapacket.com/100mb.bin" \
    | awk '{s+=$1} END{print s+0}')
t1=$(date +%s%N)
ms=$(( (t1 - t0) / 1000000 ))

set -- $single
code=${1:-000}; size=${2:-0}; spd=${3:-0}
awk -v c="$code" -v z="$size" -v s="$spd" -v b="$tot" -v m="$ms" \
    -v n="$n" -v p="$POPS" 'BEGIN{
    printf "HTTP %s | 单流 %.0f Mbps (%.0f MB) | %d 流(%s) 合计 %.0f Mbps (%.0f MB / %.1f s)\n",
        c, s*8/1e6, z/1e6, n, p, b*8/(m/1000)/1e6, b/1e6, m/1000 }'
