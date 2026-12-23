#!/usr/bin/env bash
# net-limit.sh —— 单机限速（出口 htb+fq / 可选入口 ifb），带所有权保护与开机持久化
# 用法:
#   net-limit.sh apply --rate 200 [--iface eth0] [--burst KB] [--ingress 200] [--force]
#   net-limit.sh status
#   net-limit.sh remove [--force] [--iface eth0]
# 设计要点:
#   · 出口整形在 root htb 1: 上做，类下挂 fq maxrate，保留 BBR 需要的 pacing
#   · 入口整形走 ifb0，只有显式给 --ingress 才建
#   · 只接管「内核默认队列」或自己装过的 root htb 1:；遇到别人的 htb/tbf 直接拒绝（除非 --force）
#   · remove 只在有 state 且 root 仍是本脚本的 htb 1: 时才拆；无 state 直接拒绝，--force 才按网卡清
#   · 状态落 /var/lib/net-limit/state，systemd 单元开机重放、停止时拆卸
set -uo pipefail

STATE_DIR=${NET_LIMIT_STATE_DIR:-/var/lib/net-limit}
STATE=$STATE_DIR/state
UNIT=${NET_LIMIT_UNIT:-/etc/systemd/system/net-limit.service}
BIN=${NET_LIMIT_BIN:-/usr/local/sbin/net-limit.sh}
SYSTEMCTL=${NET_LIMIT_SYSTEMCTL:-systemctl}
EG_CLASS=1:10
EG_FQ=100:
EG_HANDLE=1:
IG_HANDLE=2:
IG_CLASS=2:11
IG_FQ=200:
IFB=ifb0
IFB_CREATED=0
OLD_STATE_BACKUP=""

die() { printf 'ng: %s\n' "$*" >&2; exit 1; }
fail() { printf 'ng: %s\n' "$*" >&2; return 1; }
say() { printf '%s\n' "$*"; }

[ "$(id -u)" = 0 ] || die "需要 root"
command -v tc >/dev/null || die "缺少 tc（iproute2）"

default_iface() {
    ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' \
    || ip -6 route get 2001:4860:4860::8888 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

root_qdisc_line() {
    tc qdisc show dev "$1" 2>/dev/null | awk '$1=="qdisc"{for(i=1;i<=NF;i++) if($i=="root"){print; exit}}'
}
root_qdisc_type() { root_qdisc_line "$1" | awk '{print $2}'; }
root_qdisc_handle() { root_qdisc_line "$1" | awk '{print $3}'; }

state_field() { [ -f "$1" ] && awk -F= -v k="$2" '$1==k{print $2}' "$1" 2>/dev/null; }
state_get() { state_field "$STATE" "$1"; }

is_owned() { # $1=dev：state 记录的网卡一致，且 root 仍是本脚本的 htb 1:
    [ "$(state_get IFACE)" = "$1" ] || return 1
    [ "$(root_qdisc_type "$1")" = "htb" ] || return 1
    [ "$(root_qdisc_handle "$1")" = "$EG_HANDLE" ]
}

burst_for() {  # Mbps → KB：约 10ms 的令牌量（rate×10/8），下限 64KB，上限 1024KB
    local m=$1
    local b=$(( m * 10 / 8 ))
    [ "$b" -lt 64 ] && b=64
    [ "$b" -gt 1024 ] && b=1024
    printf '%s' "$b"
}

apply_egress() {  # dev rate burst；失败时清理已建的 root，由调用方决定报错/回滚
    local dev=$1 rate=$2 burst=$3
    tc qdisc del dev "$dev" root >/dev/null 2>&1 || true
    if ! tc qdisc add dev "$dev" root handle "$EG_HANDLE" htb default 10 >/dev/null; then
        fail "安装 htb 失败（内核可能缺 sch_htb）"; return 1
    fi
    if ! tc class add dev "$dev" parent "$EG_HANDLE" classid "$EG_CLASS" htb \
        rate "${rate}mbit" ceil "${rate}mbit" burst "${burst}kb" cburst "${burst}kb" quantum 1500 >/dev/null; then
        tc qdisc del dev "$dev" root >/dev/null 2>&1 || true
        fail "创建 htb 类失败"; return 1
    fi
    if tc qdisc add dev "$dev" parent "$EG_CLASS" handle "$EG_FQ" fq maxrate "${rate}mbit" >/dev/null 2>&1; then
        :
    else
        tc qdisc add dev "$dev" parent "$EG_CLASS" handle "$EG_FQ" fq_codel >/dev/null 2>&1 \
            || say "warn: 类下未能挂 fq/fq_codel，BBR pacing 会退化"
    fi
}

cleanup_ingress() {  # $1=dev：删除入口钩子与 ifb（IFB_CREATED=1 时连 ifb 设备一起删）
    local dev=$1
    tc qdisc del dev "$dev" handle ffff: ingress >/dev/null 2>&1 || true
    tc qdisc del dev "$IFB" root >/dev/null 2>&1 || true
    if [ "${IFB_CREATED:-0}" = 1 ] && ip link show "$IFB" >/dev/null 2>&1; then
        ip link del "$IFB" >/dev/null 2>&1 || true
    fi
}

apply_ingress() {  # dev rate burst；失败时清理入口侧，出口 root 由调用方回滚
    local dev=$1 rate=$2 burst=$3
    modprobe ifb >/dev/null 2>&1 || true
    if ! ip link show "$IFB" >/dev/null 2>&1; then
        ip link add "$IFB" type ifb >/dev/null 2>&1 || { fail "创建 $IFB 失败（内核缺 ifb）"; return 1; }
        IFB_CREATED=1
    fi
    ip link set "$IFB" up >/dev/null 2>&1 || { fail "启用 $IFB 失败"; cleanup_ingress "$dev"; return 1; }
    tc qdisc del dev "$IFB" root >/dev/null 2>&1 || true
    tc qdisc add dev "$IFB" root handle "$IG_HANDLE" htb default 11 >/dev/null 2>&1 \
        || { fail "ifb 上安装 htb 失败"; cleanup_ingress "$dev"; return 1; }
    tc class add dev "$IFB" parent "$IG_HANDLE" classid "$IG_CLASS" htb \
        rate "${rate}mbit" ceil "${rate}mbit" burst "${burst}kb" cburst "${burst}kb" quantum 1500 >/dev/null 2>&1 \
        || { fail "ifb 类创建失败"; cleanup_ingress "$dev"; return 1; }
    tc qdisc add dev "$IFB" parent "$IG_CLASS" handle "$IG_FQ" fq_codel >/dev/null 2>&1 || true
    tc qdisc del dev "$dev" handle ffff: ingress >/dev/null 2>&1 || true
    tc qdisc add dev "$dev" handle ffff: ingress >/dev/null 2>&1 \
        || { fail "挂载 ingress 失败"; cleanup_ingress "$dev"; return 1; }
    tc filter add dev "$dev" parent ffff: protocol all u32 match u32 0 0 \
        action mirred egress redirect dev "$IFB" >/dev/null 2>&1 \
        || { fail "mirred 重定向失败（内核缺 act_mirred）"; cleanup_ingress "$dev"; return 1; }
}

remove_owned() {  # 按 state 拆除本脚本的限速（state 文件保留，由调用方决定是否删除）；root 未动时返回 2
    local dev ing root_cleaned=0
    dev=$(state_get IFACE)
    [ -n "$dev" ] || return 0
    ing=$(state_get INGRESS)
    if is_owned "$dev"; then
        tc qdisc del dev "$dev" handle ffff: ingress >/dev/null 2>&1 || true
        tc qdisc del dev "$dev" root >/dev/null 2>&1 || true
        tc qdisc replace dev "$dev" root fq >/dev/null 2>&1 || true
        root_cleaned=1
    else
        say "warn: $dev 的 root qdisc 已不是本脚本的 htb 1:（当前 $(root_qdisc_type "$dev")），root 未动"
        tc qdisc del dev "$dev" handle ffff: ingress >/dev/null 2>&1 || true
    fi
    if [ -n "$ing" ]; then
        IFB_CREATED=1
        cleanup_ingress "$dev"
        IFB_CREATED=0
    fi
    [ "$root_cleaned" = 1 ] || return 2
}

rollback_apply() {  # $1=dev $2=本次尝试的入口值；清掉半成品并恢复旧 state 配置（若有）
    local dev=$1 attempted_ing=${2:-}
    local old_iface old_rate old_burst old_ing
    tc qdisc del dev "$dev" handle ffff: ingress >/dev/null 2>&1 || true
    tc qdisc del dev "$dev" root >/dev/null 2>&1 || true
    tc qdisc replace dev "$dev" root fq >/dev/null 2>&1 || true
    if [ -n "$attempted_ing" ]; then
        IFB_CREATED=1
        cleanup_ingress "$dev"
        IFB_CREATED=0
    fi
    if [ -n "${OLD_STATE_BACKUP:-}" ] && [ -f "$OLD_STATE_BACKUP" ]; then
        old_iface=$(state_field "$OLD_STATE_BACKUP" IFACE)
        old_rate=$(state_field "$OLD_STATE_BACKUP" RATE)
        old_burst=$(state_field "$OLD_STATE_BACKUP" BURST)
        old_ing=$(state_field "$OLD_STATE_BACKUP" INGRESS)
        if [ "$old_iface" = "$dev" ] && [ -n "$old_rate" ]; then
            if apply_egress "$old_iface" "$old_rate" "${old_burst:-$(burst_for "$old_rate")}"; then
                if [ -n "$old_ing" ]; then
                    apply_ingress "$old_iface" "$old_ing" "$(burst_for "$old_ing")" \
                        || say "warn: 旧入口限速恢复失败"
                fi
            else
                say "warn: 旧出口限速恢复失败"
            fi
        fi
        cp -p "$OLD_STATE_BACKUP" "$STATE" 2>/dev/null || true
        rm -f "$OLD_STATE_BACKUP"
    else
        rm -f "$STATE"
    fi
}

install_unit() {
    local self
    self=$(readlink -f "$0") || return 1
    if [ "$self" != "$BIN" ]; then
        install -m 0755 "$self" "$BIN" || return 1
    fi
    cat > "$UNIT" <<EOF || return 1
[Unit]
Description=net-limit egress/ingress shaping
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$BIN _boot
ExecStop=$BIN remove --keep-state

[Install]
WantedBy=multi-user.target
EOF
    "$SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
    "$SYSTEMCTL" enable net-limit.service >/dev/null 2>&1 || return 1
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
            if is_owned "$IFACE"; then :; else
                [ "$FORCE" = 1 ] || die "root qdisc 已是别人的 htb（可能是代理面板下发的限速）；确认覆盖请加 --force"
            fi ;;
        *)
            [ "$FORCE" = 1 ] || die "root qdisc 是 $rt，不是内核默认队列；确认覆盖请加 --force" ;;
    esac

    prev_ing=$(state_get INGRESS)
    OLD_STATE_BACKUP=""
    if [ -f "$STATE" ]; then
        OLD_STATE_BACKUP="$STATE.old.$$"
        cp -p "$STATE" "$OLD_STATE_BACKUP" 2>/dev/null || OLD_STATE_BACKUP=""
    fi

    if ! apply_egress "$IFACE" "$RATE" "$BURST"; then
        rollback_apply "$IFACE" ""
        die "出口限速安装失败"
    fi
    ib=""
    if [ -n "$INGRESS" ]; then
        if ! apply_ingress "$IFACE" "$INGRESS" "$(burst_for "$INGRESS")"; then
            rollback_apply "$IFACE" "$INGRESS"
            die "入口限速安装失败，已回滚"
        fi
        ib=$INGRESS
    elif [ -n "${prev_ing:-}" ]; then
        # 这次不启用入口限速：清掉上次入口残留
        IFB_CREATED=1
        cleanup_ingress "$IFACE"
        IFB_CREATED=0
    fi

    mkdir -p "$STATE_DIR" || { rollback_apply "$IFACE" "$ib"; die "创建 $STATE_DIR 失败"; }
    tmp="$STATE.tmp.$$"
    {
        printf 'IFACE=%s\nRATE=%s\nBURST=%s\nINGRESS=%s\n' "$IFACE" "$RATE" "$BURST" "$ib"
    } > "$tmp" && mv -f "$tmp" "$STATE" || {
        rm -f "$tmp"
        rollback_apply "$IFACE" "$ib"
        die "写入状态文件失败，已回滚限速"
    }

    if ! install_unit; then
        rollback_apply "$IFACE" "$ib"
        die "安装开机单元失败，已回滚限速"
    fi

    rm -f "${OLD_STATE_BACKUP:-}" 2>/dev/null || true
    eg=$(tc -s qdisc show dev "$IFACE" | awk '/qdisc htb/{print "htb ok"; exit}')
    say "已限速：${IFACE} 出口 ${RATE}Mbps（burst ${BURST}KB，fq maxrate）${ib:+，入口 ${ib}Mbps}"
    tc class show dev "$IFACE" | sed 's/^/  /'
    [ -n "$eg" ] || say "warn: 未在 tc 输出里看到 htb，请用 status 复查"
    ;;
_boot)
    [ -f "$STATE" ] || exit 0
    IFACE=$(state_get IFACE); RATE=$(state_get RATE); BURST=$(state_get BURST); INGRESS=$(state_get INGRESS)
    [ -n "$IFACE" ] && [ -n "$RATE" ] || exit 0
    apply_egress "$IFACE" "$RATE" "${BURST:-$(burst_for "$RATE")}" || exit 1
    if [ -n "${INGRESS:-}" ]; then
        apply_ingress "$IFACE" "$INGRESS" "$(burst_for "$INGRESS")" || {
            tc qdisc del dev "$IFACE" root >/dev/null 2>&1 || true
            tc qdisc replace dev "$IFACE" root fq >/dev/null 2>&1 || true
            exit 1
        }
    fi
    exit 0
    ;;
status)
    IFACE=$(state_get IFACE); [ -n "$IFACE" ] || IFACE=$(default_iface)
    say "网卡: $IFACE   当前 root qdisc: $(root_qdisc_type "$IFACE") $(root_qdisc_handle "$IFACE")"
    if [ -f "$STATE" ]; then
        if is_owned "$IFACE"; then
            owner="本脚本 htb 1:"
        else
            owner="非本脚本（state 记录 $IFACE / htb 1:，但当前 root 不符）"
        fi
        say "限速: 出口 $(state_get RATE)Mbps (burst $(state_get BURST)KB)$( [ -n "$(state_get INGRESS)" ] && echo "，入口 $(state_get INGRESS)Mbps")  所有权: $owner"
    else
        say "限速: 未设置（本脚本无记录）"
    fi
    say "-- 类与队列 --"
    tc class show dev "$IFACE" 2>/dev/null | sed 's/^/  /'
    tc qdisc show dev "$IFACE" 2>/dev/null | sed 's/^/  /'
    ip link show "$IFB" >/dev/null 2>&1 && { say "-- 入口(ifb) --"; tc class show dev "$IFB" 2>/dev/null | sed 's/^/  /'; }
    say "-- 计数器 --"
    tc -s qdisc show dev "$IFACE" 2>/dev/null | awk '/qdisc htb|qdisc fq/{p=1} p&&/Sent|dropped|backlog/{print "  "$0}' | head -8
    "$SYSTEMCTL" is-enabled net-limit.service >/dev/null 2>&1 && say "开机持久化: 已启用" || say "开机持久化: 未启用"
    ;;
remove)
    FORCE=0; KEEP=0; R_IFACE=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) FORCE=1; shift;;
            --keep-state) KEEP=1; shift;;
            --iface) R_IFACE=${2:-}; shift 2;;
            *) die "未知参数 $1";;
        esac
    done
    if [ "$KEEP" = 1 ]; then
        # systemd ExecStop 路径：有 state 就按 state 拆，没有就当无操作
        [ -f "$STATE" ] || exit 0
        remove_owned
        exit 0
    fi
    if [ -f "$STATE" ]; then
        root_cleaned=0
        if remove_owned; then root_cleaned=1; fi
        rm -f "$STATE"
        "$SYSTEMCTL" disable --now net-limit.service >/dev/null 2>&1 || true
        if [ "$root_cleaned" = 1 ]; then
            say "已移除限速，root qdisc 恢复 fq"
        else
            say "已删除 state 并停用开机单元；root qdisc 非本脚本的 htb 1:，未改动"
        fi
    elif [ "$FORCE" = 1 ]; then
        dev=${R_IFACE:-$(default_iface)}
        [ -n "$dev" ] || die "找不到默认网卡，用 --iface 指定"
        rt=$(root_qdisc_type "$dev")
        [ "$rt" = "htb" ] || die "$dev 的 root qdisc 是 ${rt:-空}，不是 htb，无需清理"
        tc qdisc del dev "$dev" root >/dev/null 2>&1 || true
        tc qdisc replace dev "$dev" root fq >/dev/null 2>&1 || true
        say "已按 --force 清理 $dev 上的 htb（root → fq）"
    else
        die "没有状态文件 $STATE，本脚本未记录到限速；确认清理其它 htb 请加 --force [--iface DEV]"
    fi
    ;;
*)
    sed -n '2,11p' "$(readlink -f "$0")"
    exit 1
    ;;
esac
