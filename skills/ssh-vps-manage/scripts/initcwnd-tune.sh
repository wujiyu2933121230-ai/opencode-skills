#!/usr/bin/env bash
# initcwnd-tune.sh — 默认路由 initcwnd/initrwnd 32（带 systemd 开机持久化）
# 用法: bash initcwnd-tune.sh {status|apply|check|revert}
# 适用: Debian/Ubuntu + systemd；仅改默认路由的 initcwnd/initrwnd，不碰 qdisc/sysctl。
set -uo pipefail

CMD="${1:-status}"
CWND="${INITCWND:-32}"
BIN=${INITCWND_BIN:-/usr/local/sbin/initcwnd-tune.sh}
UNIT=${INITCWND_UNIT:-/etc/systemd/system/initcwnd-tune.service}
SYSTEMCTL=${INITCWND_SYSTEMCTL:-systemctl}

info() { printf '[OK] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*"; }
err() { printf '[x] %s\n' "$*" >&2; }
need_root() { [ "$(id -u)" = 0 ] || { err "需要 root 运行"; exit 1; }; }

clean_route() {
    # 去掉已有的 initcwnd/initrwnd（以及 v6 RA 的 expires / nhid），其余属性原样保留
    printf '%s' "$1" | sed -E 's/ initcwnd [0-9]+//g; s/ initrwnd [0-9]+//g; s/ expires [0-9]+sec//g; s/ nhid [0-9]+//g; s/[[:space:]]+/ /g; s/^ //; s/ $//'
}

route_get() { # $1 = -4|-6
    ip "$1" route show default 2>/dev/null | head -1
}

route_apply_one() { # $1 = -4|-6 ; 成功返回 0，无默认路由返回 0 但输出 SKIP
    local fam=$1 r clean
    r=$(route_get "$fam")
    [ -n "$r" ] || { printf 'SKIP'; return 0; }
    clean=$(clean_route "$r")
    # shellcheck disable=SC2086
    if ip "$fam" route change $clean initcwnd "$CWND" initrwnd "$CWND" >/dev/null 2>&1; then
        return 0
    fi
    warn "route change 失败（$fam），改用 route replace 重试"
    # shellcheck disable=SC2086
    if ip "$fam" route replace $clean initcwnd "$CWND" initrwnd "$CWND" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

apply_routes() {
    local fam r
    for fam in -4 -6; do
        r=$(route_get "$fam")
        [ -n "$r" ] || continue
        route_apply_one "$fam" || { err "设置默认路由 initcwnd 失败（$fam）"; return 1; }
    done
    return 0
}

revert_routes() {
    local fam r clean
    for fam in -4 -6; do
        r=$(route_get "$fam")
        [ -n "$r" ] || continue
        clean=$(clean_route "$r")
        # shellcheck disable=SC2086
        ip "$fam" route change $clean >/dev/null 2>&1 || true
    done
}

install_unit() {
    need_root
    if [ "$(readlink -f "$0" 2>/dev/null)" != "$BIN" ]; then
        install -m 0755 "$(readlink -f "$0")" "$BIN" || { err "安装 $BIN 失败"; return 1; }
    fi
    cat > "$UNIT" <<EOF
[Unit]
Description=initcwnd $CWND on default routes
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$BIN _boot

[Install]
WantedBy=multi-user.target
EOF
    "$SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
    if ! "$SYSTEMCTL" enable initcwnd-tune.service >/dev/null 2>&1; then
        rm -f "$UNIT"
        "$SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
        err "enable initcwnd-tune.service 失败"
        return 1
    fi
}

show_status() {
    local fam r mark bad=0
    echo "== initcwnd 状态（期望 $CWND）=="
    for fam in -4 -6; do
        r=$(route_get "$fam")
        if [ -z "$r" ]; then
            printf '  IPv%s: 无默认路由（跳过）\n' "${fam#-}"
            continue
        fi
        if printf '%s' "$r" | grep -q "initcwnd $CWND" && printf '%s' "$r" | grep -q "initrwnd $CWND"; then
            mark=OK
        else
            mark=MISMATCH; bad=1
        fi
        printf '  IPv%s: %s [%s]\n' "${fam#-}" "$r" "$mark"
    done
    if "$SYSTEMCTL" is-enabled initcwnd-tune.service >/dev/null 2>&1; then
        echo "开机单元: initcwnd-tune.service enabled（$("$SYSTEMCTL" is-active initcwnd-tune.service 2>/dev/null)）"
    else
        echo "开机单元: initcwnd-tune.service 未启用"
    fi
    return "$bad"
}

check_all() {
    local fam r bad=0
    for fam in -4 -6; do
        r=$(route_get "$fam")
        [ -n "$r" ] || continue
        if ! printf '%s' "$r" | grep -q "initcwnd $CWND" || ! printf '%s' "$r" | grep -q "initrwnd $CWND"; then
            err "MISMATCH IPv${fam#-}: $r"
            bad=1
        fi
    done
    return "$bad"
}

case "$CMD" in
apply)
    need_root
    if ! apply_routes; then
        revert_routes
        err "设置 initcwnd 失败，已还原路由参数"
        exit 1
    fi
    if ! check_all; then
        revert_routes
        err "逐族回读失败，已还原路由参数"
        exit 1
    fi
    if ! install_unit; then
        revert_routes
        err "写入开机单元失败，已还原路由参数"
        exit 1
    fi
    info "已应用 initcwnd/initrwnd $CWND，开机由 initcwnd-tune.service 重放"
    show_status || true
    ;;
_boot)
    # 等默认路由出现（最多约 20s），再补 initcwnd
    for _ in $(seq 1 10); do
        [ -n "$(route_get -4)" ] || [ -n "$(route_get -6)" ] && break
        sleep 2
    done
    if ! apply_routes >/dev/null 2>&1; then
        err "开机重放 initcwnd 失败"
        exit 1
    fi
    ;;
status)
    show_status
    ;;
check)
    check_all
    ;;
revert)
    need_root
    revert_routes
    "$SYSTEMCTL" disable --now initcwnd-tune.service >/dev/null 2>&1 || true
    rm -f "$UNIT"
    "$SYSTEMCTL" daemon-reload >/dev/null 2>&1 || true
    info "已移除默认路由 initcwnd/initrwnd 与开机单元（脚本保留在 $BIN）"
    ;;
*)
    sed -n '2,6p' "$(readlink -f "$0")"
    exit 1
    ;;
esac
