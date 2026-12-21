#!/usr/bin/env bash
# bbr-tune.sh — BBR TCP 调优（Debian / Ubuntu，Hermes 通过 SSH 执行用）
# 用法: bash bbr-tune.sh {status|apply|check|revert}
set -uo pipefail

CMD="${1:-status}"
CONF="${BBR_CONF:-/etc/sysctl.d/zzz-vps-net.conf}"
SYSCTL_CONF="${SYSCTL_CONF:-/etc/sysctl.conf}"
BACKUP_DIR="${BBR_BACKUP_DIR:-/root/vps-bbr-backup}"

KEYS=(
  "net.core.default_qdisc=fq"
  "net.ipv4.tcp_congestion_control=bbr"
  "net.core.rmem_max=16777216"
  "net.core.wmem_max=16777216"
  "net.ipv4.tcp_rmem=4096 87380 16777216"
  "net.ipv4.tcp_wmem=4096 65536 16777216"
  "net.core.somaxconn=8192"
  "net.ipv4.tcp_max_syn_backlog=8192"
  "net.ipv4.tcp_fastopen=3"
  "net.ipv4.tcp_mtu_probing=1"
  "net.ipv4.tcp_slow_start_after_idle=0"
)

info() { printf '[OK] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*"; }
err()  { printf '[x] %s\n' "$*" >&2; }

norm() { tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }
key_path() { printf '/proc/sys/%s' "${1//./\/}"; }
key_exists() { [ -e "$(key_path "$1")" ]; }
sysctl_get() { sysctl -n "$1" 2>/dev/null | norm; }

need_root() {
    if [ "$(id -u)" != 0 ]; then
        err "需要 root 运行"
        exit 1
    fi
}

live_qdisc() {
    local iface q
    iface=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    [ -n "$iface" ] || return 0
    q=$(tc qdisc show dev "$iface" 2>/dev/null | awk 'NR==1{print $2}')
    [ -n "$q" ] && printf '%s=%s' "$iface" "$q"
}

bbr_supported() {
    grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null && return 0
    modprobe tcp_bbr 2>/dev/null || true
    grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null
}

show_status() {
    local bad=0 kv k v vn got mark live
    echo "== BBR / 网络参数状态 =="
    echo "kernel: $(uname -r 2>/dev/null || echo '?')"
    if [ -r /proc/sys/net/ipv4/tcp_available_congestion_control ]; then
        echo "available cc: $(cat /proc/sys/net/ipv4/tcp_available_congestion_control)"
    else
        echo "available cc: 未知"
    fi
    for kv in "${KEYS[@]}"; do
        k=${kv%%=*}; v=${kv#*=}; vn=$(printf '%s\n' "$v" | norm)
        if key_exists "$k"; then
            got=$(sysctl_get "$k")
            if [ "$got" = "$vn" ]; then mark=OK; else mark=MISMATCH; bad=1; fi
            printf '  %-38s %-24s 期望 %-24s [%s]\n' "$k" "${got:-?}" "$vn" "$mark"
        else
            printf '  %-38s （本机没有这个参数，apply 时跳过）\n' "$k"
        fi
    done
    echo "配置文件: $CONF $([ -f "$CONF" ] && echo 存在 || echo 不存在)"
    live=$(live_qdisc || true)
    echo "网卡实际队列: ${live:-未知}"
    if [ -f "$BACKUP_DIR/snapshot.ok" ]; then
        echo "调优前备份: $BACKUP_DIR"
    else
        echo "调优前备份: 无"
    fi
    return "$bad"
}

check_all() {
    local bad=0 kv k v vn got
    for kv in "${KEYS[@]}"; do
        k=${kv%%=*}; v=${kv#*=}; vn=$(printf '%s\n' "$v" | norm)
        key_exists "$k" || continue
        got=$(sysctl_get "$k")
        if [ "$got" != "$vn" ]; then
            err "MISMATCH $k = ${got:-?}（期望 $vn）"
            bad=1
        fi
    done
    return "$bad"
}

snapshot_once() {
    local kv k
    [ -f "$BACKUP_DIR/snapshot.ok" ] && return 0
    mkdir -p "$BACKUP_DIR" || return 1
    rm -f "$BACKUP_DIR/conf.bak" "$BACKUP_DIR/sysctl.conf.bak" "$BACKUP_DIR/sysctl.real.path"
    if [ -f "$CONF" ]; then
        cp -a "$CONF" "$BACKUP_DIR/conf.bak" || return 1
    fi
    : > "$BACKUP_DIR/prev.txt"
    for kv in "${KEYS[@]}"; do
        k=${kv%%=*}
        key_exists "$k" || continue
        printf '%s\t%s\n' "$k" "$(sysctl_get "$k")" >> "$BACKUP_DIR/prev.txt"
    done
    if [ -e "$SYSCTL_CONF" ]; then
        local real
        real=$(readlink -f "$SYSCTL_CONF" 2>/dev/null || true)
        if [ -n "$real" ] && [ -f "$real" ]; then
            cp -a "$real" "$BACKUP_DIR/sysctl.conf.bak" || true
            printf '%s' "$real" > "$BACKUP_DIR/sysctl.real.path"
        fi
    fi
    : > "$BACKUP_DIR/snapshot.ok"
}

comment_conflicts() {
    [ -f "$BACKUP_DIR/sysctl.real.path" ] || return 0
    local real kv k esc
    real=$(cat "$BACKUP_DIR/sysctl.real.path" 2>/dev/null || true)
    [ -n "$real" ] && [ -f "$real" ] || return 0
    for kv in "${KEYS[@]}"; do
        k=${kv%%=*}
        esc=${k//./\\.}
        sed -i -E "s|^[[:space:]]*${esc}[[:space:]]*=.*|# [bbr-tune] &|" "$real" 2>/dev/null || true
    done
}

write_conf() {
    local tmp kv k ok_any=0
    tmp=$(mktemp) || return 1
    {
        echo "# 由 bbr-tune.sh 生成：fq + bbr，16MB 缓冲上限"
        echo "# /etc/sysctl.conf 中的同名键由脚本注释，避免最后加载覆盖本文件"
    } > "$tmp"
    for kv in "${KEYS[@]}"; do
        k=${kv%%=*}
        if key_exists "$k"; then
            printf '%s\n' "$kv" >> "$tmp"
            ok_any=1
        else
            warn "本机缺少参数 $k，跳过"
        fi
    done
    if [ "$ok_any" -ne 1 ]; then
        rm -f "$tmp"
        return 1
    fi
    install -m 0644 "$tmp" "$CONF" || { rm -f "$tmp"; return 1; }
    rm -f "$tmp"
}

restore_snapshot() {
    local kv k v real
    if [ -f "$BACKUP_DIR/conf.bak" ]; then
        cp -a "$BACKUP_DIR/conf.bak" "$CONF" 2>/dev/null || true
    else
        rm -f "$CONF"
    fi
    if [ -f "$BACKUP_DIR/sysctl.real.path" ] && [ -f "$BACKUP_DIR/sysctl.conf.bak" ]; then
        real=$(cat "$BACKUP_DIR/sysctl.real.path" 2>/dev/null || true)
        if [ -n "$real" ]; then
            cp -a "$BACKUP_DIR/sysctl.conf.bak" "$real" 2>/dev/null || true
        fi
    fi
    if [ -f "$BACKUP_DIR/prev.txt" ]; then
        while IFS=$'\t' read -r k v; do
            [ -n "$k" ] || continue
            sysctl -w "$k=$v" >/dev/null 2>&1 || true
        done < "$BACKUP_DIR/prev.txt"
    fi
}

apply_bbr() {
    local out live
    need_root
    if ! command -v sysctl >/dev/null 2>&1; then
        err "找不到 sysctl（缺少 procps）"
        exit 1
    fi
    if ! bbr_supported; then
        err "当前内核不支持 BBR（tcp_available_congestion_control 里没有 bbr）"
        exit 1
    fi
    if ! key_exists net.ipv4.tcp_congestion_control; then
        err "本机缺少 net.ipv4.tcp_congestion_control，无法继续"
        exit 1
    fi
    if ! snapshot_once; then
        err "创建调优前快照失败"
        exit 1
    fi
    if ! write_conf; then
        err "写入 $CONF 失败"
        restore_snapshot
        rm -f "$BACKUP_DIR/snapshot.ok"
        exit 1
    fi
    comment_conflicts
    if ! out=$(sysctl -p "$CONF" 2>&1); then
        err "sysctl -p 失败：$out"
        restore_snapshot
        rm -f "$BACKUP_DIR/snapshot.ok"
        exit 1
    fi
    if ! check_all; then
        err "逐键校验失败，自动回滚"
        restore_snapshot
        rm -f "$BACKUP_DIR/snapshot.ok"
        exit 1
    fi
    info "已应用 BBR 配置：$CONF"
    live=$(live_qdisc || true)
    if [ -n "$live" ]; then
        echo "网卡实际队列: $live"
        case "$live" in
            *=fq) ;;
            *)
                warn "net.core.default_qdisc 只对新建网卡生效；当前网卡要重启后才会切到 fq（期间 BBR 靠内核 TCP pacing，4.20+ 可用）"
                warn "不要直接 tc qdisc replace，以免覆盖机器上已有的 HTB/CAKE 限速"
                ;;
        esac
    else
        echo "网卡实际队列: 未知（没有默认路由？）"
    fi
    echo "调优前配置与运行时值备份在: $BACKUP_DIR"
    info "apply 完成：逐键回读全部匹配"
}

revert_bbr() {
    local bad=0 k v got
    need_root
    if [ ! -f "$BACKUP_DIR/snapshot.ok" ]; then
        err "没有找到可还原的快照（$BACKUP_DIR/snapshot.ok）"
        exit 1
    fi
    restore_snapshot
    if [ -f "$BACKUP_DIR/prev.txt" ]; then
        while IFS=$'\t' read -r k v; do
            [ -n "$k" ] || continue
            got=$(sysctl_get "$k")
            if [ "$got" != "$v" ]; then
                warn "$k = ${got:-?}（期望回到 $v）"
                bad=1
            fi
        done < "$BACKUP_DIR/prev.txt"
    fi
    rm -f "$BACKUP_DIR/snapshot.ok"
    if [ "$bad" -eq 0 ]; then
        info "已还原到调优前的状态"
    else
        warn "部分参数没有回到原值，请检查上面列出的键"
        exit 1
    fi
}

usage() {
    cat <<'EOF'
bbr-tune.sh — BBR 网络调优（Debian / Ubuntu）

用法: bash bbr-tune.sh {status|apply|check|revert}
  status   只读查看当前 BBR/网络参数、配置文件、网卡实际队列、备份状态
  check    同 status，但有任何期望值不匹配时退出码为 1
  apply    写入 /etc/sysctl.d/zzz-vps-net.conf 并逐键校验；失败自动回滚
  revert   恢复到 apply 之前的配置文件和运行时值

备份目录：/root/vps-bbr-backup
EOF
}

case "$CMD" in
    status) show_status; exit 0 ;;
    check)  show_status; exit $? ;;
    apply)  apply_bbr ;;
    revert) revert_bbr ;;
    -h|--help|help) usage ;;
    *) usage >&2; exit 2 ;;
esac
