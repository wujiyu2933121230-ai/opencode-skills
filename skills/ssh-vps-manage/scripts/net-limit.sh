#!/usr/bin/env bash
# net-limit.sh —— 单机限速（出口 htb+fq / 可选入口 ifb），带所有权保护与开机持久化
# 用法:
#   net-limit.sh apply --rate 200 [--iface eth0] [--burst KB] [--ingress 200] [--force]
#   net-limit.sh status
#   net-limit.sh remove
# 设计要点:
#   · 出口整形在 root htb 上做，类下挂 fq maxrate，保留 BBR 需要的 pacing
#   · 入口整形走 ifb0，只有显式给 --ingress 才建
#   · 只接管「内核默认队列」或自己装过的 root qdisc；遇到别人的 htb/tbf 直接拒绝（除非 --force）
#   · 状态落 /var/lib/net-limit/state，systemd 单元开机重放、停止时拆卸
set -uo pipefail

STATE_DIR=/var/lib/net-limit
STATE=$STATE_DIR/state
UNIT=/etc/systemd/system/net-limit.service
BIN=/usr/local/sbin/net-limit.sh
EG_CLASS=1:10
EG_FQ=100:
IG_CLASS=2:11
IG_FQ=200:
IFB=ifb0

die() { printf 'ng: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

[ "$(id -u)" = 0 ] || die "需要 root"
command -v tc >/dev/null || die "缺少 tc（iproute2）"

default_iface() {
    ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' \
    || ip -6 route get 2001:4860:4860::8888 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

root_qdisc_type() {
    tc qdisc show dev "$1" 2>/dev/null | awk '$1=="qdisc"{for(i=1;i<=NF;i++) if($i=="root"){print $2; exit}}'
}

state_get() { [ -f "$STATE" ] && awk -F= -v k="$1" '$1==k{print $2}' "$STATE" 2>/dev/null; }

is_owned() {
    [ "$(state_get IFACE)" = "$1" ] && [ "$(state_get RATE)" = "${2:-$(state_get RATE)}" ]
}

burst_for() {  # Mbps → KB：约 1/8 秒的令牌量，下限 16KB，上限 1024KB
    local m=$1
    local b=$(( m * 10 / 8 ))     # 约 10ms 的令牌量
    [ "$b" -lt 64 ] && b=64
    [ "$b" -gt 1024 ] && b=1024
    printf '%s' "$b"
}

apply_egress() {
    local dev=$1 rate=$2 burst=$3
    tc qdisc del dev "$dev" root >/dev/null 2>&1 || true
    tc qdisc add dev "$dev" root handle 1: htb default 10 >/dev/null \
        || die "安装 htb 失败（内核可能缺 sch_htb）"
    tc class add dev "$dev" parent 1: classid "$EG_CLASS" htb \
        rate "${rate}mbit" ceil "${rate}mbit" burst "${burst}kb" cburst "${burst}kb" quantum 1500 >/dev/null \
        || die "创建 htb 类失败"
    if tc qdisc add dev "$dev" parent "$EG_CLASS" handle "$EG_FQ" fq maxrate "${rate}mbit" >/dev/null 2>&1; then
        :
    else
        tc qdisc add dev "$dev" parent "$EG_CLASS" handle "$EG_FQ" fq_codel >/dev/null 2>&1 \
            || say "warn: 类下未能挂 fq/fq_codel，BBR pacing 会退化"
    fi
}

apply_ingress() {
    local dev=$1 rate=$2 burst=$3
    modprobe ifb >/dev/null 2>&1 || true
    ip link show "$IFB" >/dev/null 2>&1 || ip link add "$IFB" type ifb || die "创建 $IFB 失败（内核缺 ifb）"
    ip link set "$IFB" up
    tc qdisc del dev "$IFB" root >/dev/null 2>&1 || true
    tc qdisc add dev "$IFB" root handle 2: htb default 11 >/dev/null || die "ifb 上安装 htb 失败"
    tc class add dev "$IFB" parent 2: classid "$IG_CLASS" htb \
        rate "${rate}mbit" ceil "${rate}mbit" burst "${burst}kb" cburst "${burst}kb" quantum 1500 >/dev/null || die "ifb 类创建失败"
    tc qdisc add dev "$IFB" parent "$IG_CLASS" handle "$IG_FQ" fq_codel >/dev/null 2>&1 || true
    tc qdisc del dev "$dev" handle ffff: ingress >/dev/null 2>&1 || true
    tc qdisc add dev "$dev" handle ffff: ingress >/dev/null || die "挂载 ingress 失败"
    tc filter add dev "$dev" parent ffff: protocol all u32 match u32 0 0 \
        action mirred egress redirect dev "$IFB" >/dev/null || die "mirred 重定向失败（内核缺 act_mirred）"
}

remove_all() {
    local dev; dev=$(state_get IFACE); [ -n "$dev" ] || dev=$(default_iface)
    if [ -n "$dev" ]; then
        tc qdisc del dev "$dev" handle ffff: ingress >/dev/null 2>&1 || true
        tc qdisc del dev "$dev" root >/dev/null 2>&1 || true
        tc qdisc replace dev "$dev" root fq >/dev/null 2>&1 || true
    fi
    if ip link show "$IFB" >/dev/null 2>&1; then
        tc qdisc del dev "$IFB" root >/dev/null 2>&1 || true
        ip link del "$IFB" >/dev/null 2>&1 || true
    fi
    if [ "${1:-}" != "--keep-state" ]; then
        rm -f "$STATE"
        systemctl disable --now net-limit.service >/dev/null 2>&1 || true
    fi
}

install_unit() {
    install -m 0755 "$(readlink -f "$0")" "$BIN" 2>/dev/null || cp -f "$(readlink -f "$0")" "$BIN"
    cat > "$UNIT" <<EOF
[Unit]
Description=net-limit egress/ingress shaping
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$BIN _boot
ExecStop=$BIN remove --keep-state
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable net-limit.service >/dev/null 2>&1 || true
}

# ---------------- 子命令 ----------------
cmd=${1:-status}; shift || true

case "$cmd" in
apply)
    RATE=""; IFACE=""; BURST=""; INGRESS=""; FORCE=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --rate) RATE=${2:-}; shift 2;;
            --iface) IFACE=${2:-}; shift 2;;
            --burst) BURST=${2:-}; shift 2;;
            --ingress) INGRESS=${2:-}; shift 2;;
            --force) FORCE=1; shift;;
            *) die "未知参数 $1";;
        esac
    done
    [[ "${RATE:-}" =~ ^[0-9]+$ ]] && [ "$RATE" -ge 1 ] || die "--rate 需要正整数（Mbps）"
    [ -n "$IFACE" ] || IFACE=$(default_iface)
    [ -n "$IFACE" ] || die "找不到默认网卡，用 --iface 指定"
    ip link show "$IFACE" >/dev/null 2>&1 || die "网卡 $IFACE 不存在"
    [ -n "$BURST" ] || BURST=$(burst_for "$RATE")
    [[ "$BURST" =~ ^[0-9]+$ ]] || die "--burst 需要正整数（KB）"
    if [ -n "$INGRESS" ] && ! [[ "$INGRESS" =~ ^[0-9]+$ ]]; then die "--ingress 需要正整数"; fi

    rt=$(root_qdisc_type "$IFACE")
    case "$rt" in
        ""|fq|fq_codel|pfifo_fast|noqueue|mq) : ;;
        htb)
            if [ "$(state_get IFACE)" = "$IFACE" ]; then : ; else
                [ "$FORCE" = 1 ] || die "root qdisc 已是别人的 htb（可能是代理面板下发的限速），确认要覆盖请加 --force"
            fi ;;
        *)
            [ "$FORCE" = 1 ] || die "root qdisc 是 $rt，不是内核默认队列；确认覆盖请加 --force" ;;
    esac

    apply_egress "$IFACE" "$RATE" "$BURST"
    ib=""
    if [ -n "$INGRESS" ]; then
        ib=$INGRESS
        apply_ingress "$IFACE" "$INGRESS" "$(burst_for "$INGRESS")"
    fi

    mkdir -p "$STATE_DIR"
    {
        echo "IFACE=$IFACE"; echo "RATE=$RATE"; echo "BURST=$BURST"; echo "INGRESS=$ib"
    } > "$STATE"
    install_unit

    eg=$(tc -s qdisc show dev "$IFACE" | awk '/qdisc htb/{print "htb ok"; exit}')
    say "已限速：${IFACE} 出口 ${RATE}Mbps（burst ${BURST}KB，fq maxrate）${ib:+，入口 ${ib}Mbps}"
    tc class show dev "$IFACE" | sed 's/^/  /'
    [ -n "$eg" ] || say "warn: 未在 tc 输出里看到 htb，请用 status 复查"
    ;;
_boot)
    [ -f "$STATE" ] || exit 0
    IFACE=$(state_get IFACE); RATE=$(state_get RATE); BURST=$(state_get BURST); INGRESS=$(state_get INGRESS)
    [ -n "$IFACE" ] && [ -n "$RATE" ] || exit 0
    apply_egress "$IFACE" "$RATE" "${BURST:-$(burst_for "$RATE")}"
    [ -n "${INGRESS:-}" ] && apply_ingress "$IFACE" "$INGRESS" "$(burst_for "$INGRESS")"
    exit 0
    ;;
status)
    IFACE=$(state_get IFACE); [ -n "$IFACE" ] || IFACE=$(default_iface)
    say "网卡: $IFACE   当前 root qdisc: $(root_qdisc_type "$IFACE")"
    if [ -f "$STATE" ]; then
        say "限速: 出口 $(state_get RATE)Mbps (burst $(state_get BURST)KB)$( [ -n "$(state_get INGRESS)" ] && echo "，入口 $(state_get INGRESS)Mbps")"
    else
        say "限速: 未设置（本脚本无记录）"
    fi
    say "-- 类与队列 --"
    tc class show dev "$IFACE" 2>/dev/null | sed 's/^/  /'
    tc qdisc show dev "$IFACE" 2>/dev/null | sed 's/^/  /'
    ip link show "$IFB" >/dev/null 2>&1 && { say "-- 入口(ifb) --"; tc class show dev "$IFB" 2>/dev/null | sed 's/^/  /'; }
    say "-- 计数器 --"
    tc -s qdisc show dev "$IFACE" 2>/dev/null | awk '/qdisc htb|qdisc fq/{p=1} p&&/Sent|dropped|backlog/{print "  "$0}' | head -8
    systemctl is-enabled net-limit.service >/dev/null 2>&1 && say "开机持久化: 已启用" || say "开机持久化: 未启用"
    ;;
remove)
    remove_all "$@"
    say "已移除限速，root qdisc 恢复 fq"
    ;;
*)
    sed -n '2,12p' "$(readlink -f "$0")"
    exit 1
    ;;
esac
