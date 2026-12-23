#!/usr/bin/env bash
# Offline behavioral tests for net-limit.sh and initcwnd-tune.sh.
# Uses fake id/tc/ip/systemctl in a temp PATH: never touches real qdiscs, routes or systemd.
# Works as a normal user (CI) or root.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
NET_LIMIT="$SCRIPT_DIR/net-limit.sh"
INITCWND="$SCRIPT_DIR/initcwnd-tune.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sshvps-net-offline.XXXXXX")"
FAKE="$TMP/fake"
BIN="$TMP/bin"
mkdir -p "$FAKE" "$BIN"
trap 'rm -rf "$TMP"' EXIT

NL_STATE_DIR="$TMP/nl-state"
NL_UNIT="$TMP/net-limit.service"
NL_BIN="$TMP/net-limit.sh"
ICW_UNIT="$TMP/initcwnd-tune.service"
ICW_BIN="$TMP/initcwnd-tune.sh"

passed=0
failed=0
total=0

assert_ok() {
  local name="$1"; shift
  total=$((total + 1))
  local out
  if out=$("$@" 2>&1); then
    printf '  PASS  %s\n' "$name"; passed=$((passed + 1))
  else
    printf '  FAIL  %s\n' "$name"
    printf '        %s\n' "$(printf '%s' "$out" | tail -4)"
    failed=$((failed + 1))
  fi
}
assert_fail() {
  local name="$1"; shift
  total=$((total + 1))
  local out
  if out=$("$@" 2>&1); then
    printf '  FAIL  %s (expected nonzero)\n' "$name"
    failed=$((failed + 1))
  else
    printf '  PASS  %s\n' "$name"; passed=$((passed + 1))
  fi
}
assert_true() { # name, command...
  local name="$1"; shift
  total=$((total + 1))
  if "$@" >/dev/null 2>&1; then
    printf '  PASS  %s\n' "$name"; passed=$((passed + 1))
  else
    printf '  FAIL  %s\n' "$name"; failed=$((failed + 1))
  fi
}
assert_false() {
  local name="$1"; shift
  total=$((total + 1))
  if "$@" >/dev/null 2>&1; then
    printf '  FAIL  %s\n' "$name"; failed=$((failed + 1))
  else
    printf '  PASS  %s\n' "$name"; passed=$((passed + 1))
  fi
}
assert_eq() { # name expected actual
  local name="$1" exp="$2" act="$3"
  total=$((total + 1))
  if [[ "$exp" == "$act" ]]; then
    printf '  PASS  %s\n' "$name"; passed=$((passed + 1))
  else
    printf '  FAIL  %s (expected %q, got %q)\n' "$name" "$exp" "$act"; failed=$((failed + 1))
  fi
}

write_tool() {
  local name="$1"
  cat > "$BIN/$name"
  chmod +x "$BIN/$name"
}

write_tool id <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ]; then echo 0; else echo "uid=0(root) gid=0(root)"; fi
EOF

write_tool modprobe <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

write_tool systemctl <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$FAKE_DIR/systemctl.log"
if [ "${1:-}" = "enable" ] && [ -f "$FAKE_DIR/FAIL_ENABLE" ]; then
  rm -f "$FAKE_DIR/FAIL_ENABLE"
  exit 1
fi
case "${1:-}" in
  is-enabled) exit 0 ;;
  is-active) echo active; exit 0 ;;
esac
exit 0
EOF

write_tool tc <<'EOF'
#!/usr/bin/env bash
: "${FAKE_DIR:?}"
echo "tc $*" >> "$FAKE_DIR/tc.log"
sflag=0
if [ "${1:-}" = "-s" ]; then sflag=1; shift; fi
cmd="${1:-}"; sub="${2:-}"
shift 2 2>/dev/null || shift $#
dev=""; parent=""; handle=""; kind=""; maxrate=""; prev=""
for a in "$@"; do
  case "$prev" in
    dev) dev=$a; prev=""; continue ;;
    parent) parent=$a; prev=""; continue ;;
    handle) handle=$a; prev=""; continue ;;
    maxrate) maxrate=$a; prev=""; continue ;;
  esac
  case "$a" in dev|parent|handle|maxrate) prev=$a ;; esac
  case "$a" in htb|fq|fq_codel|ingress) kind=$a ;; esac
done
case "$cmd $sub" in
  "qdisc show")
    root=$(cat "$FAKE_DIR/$dev.root" 2>/dev/null || echo "noqueue 0:")
    echo "qdisc $root root refcnt 2"
    [ -f "$FAKE_DIR/$dev.children" ] && cat "$FAKE_DIR/$dev.children"
    [ -f "$FAKE_DIR/$dev.ingress" ] && echo "qdisc ingress ffff: parent ffff:fff1 ----------------"
    [ "$sflag" = 1 ] && echo " Sent 0 bytes 0 pkt (dropped 0, overlimits 0 requeues 0) "
    ;;
  "qdisc add")
    if [ "$handle" = "ffff:" ] || [ "$kind" = ingress ]; then
      if [ -f "$FAKE_DIR/FAIL_INGRESS" ]; then rm -f "$FAKE_DIR/FAIL_INGRESS"; exit 1; fi
      touch "$FAKE_DIR/$dev.ingress"
    elif [ -n "$parent" ]; then
      line="qdisc $kind $handle parent $parent"
      [ "$kind" = "fq" ] && line="$line maxrate ${maxrate:-0mbit}"
      echo "$line" >> "$FAKE_DIR/$dev.children"
    else
      if [ -f "$FAKE_DIR/FAIL_ROOT_HTB" ]; then rm -f "$FAKE_DIR/FAIL_ROOT_HTB"; exit 1; fi
      printf '%s %s\n' "$kind" "$handle" > "$FAKE_DIR/$dev.root"
    fi
    ;;
  "qdisc replace")
    printf '%s 8001:\n' "${kind:-fq}" > "$FAKE_DIR/$dev.root"
    ;;
  "qdisc del")
    if [ "$handle" = "ffff:" ] || [ "$kind" = ingress ]; then
      rm -f "$FAKE_DIR/$dev.ingress"
    elif [ -n "$dev" ]; then
      printf 'noqueue 0:\n' > "$FAKE_DIR/$dev.root"
      rm -f "$FAKE_DIR/$dev.children"
    fi
    ;;
  "class add") exit 0 ;;
  "class show")
    [ -f "$FAKE_DIR/$dev.children" ] && cat "$FAKE_DIR/$dev.children"
    ;;
  "filter add")
    if [ -f "$FAKE_DIR/FAIL_FILTER" ]; then rm -f "$FAKE_DIR/FAIL_FILTER"; exit 1; fi
    ;;
esac
exit 0
EOF

write_tool ip <<'EOF'
#!/usr/bin/env bash
: "${FAKE_DIR:?}"
echo "ip $*" >> "$FAKE_DIR/ip.log"
fam=""
if [ "${1:-}" = "-4" ] || [ "${1:-}" = "-6" ]; then fam="${1#-}"; shift; fi
cmd="${1:-}"; sub="${2:-}"
shift 2 2>/dev/null || shift $#
case "$cmd $sub" in
  "route get") echo "1.1.1.1 dev eth0 src 10.0.0.2 uid 0" ;;
  "route show") [ -f "$FAKE_DIR/route$fam" ] && cat "$FAKE_DIR/route$fam" ;;
  "route change"|"route replace")
    if [ -f "$FAKE_DIR/FAIL_ROUTE" ]; then exit 1; fi
    printf '%s\n' "$*" > "$FAKE_DIR/route$fam"
    ;;
  "link show")
    dev="${1:-}"
    if [ "$dev" = "ifb0" ] && [ ! -f "$FAKE_DIR/link.ifb0" ]; then exit 1; fi
    echo "1: $dev: <UP> mtu 1500"
    ;;
  "link add")
    if [ -f "$FAKE_DIR/FAIL_IFB" ]; then rm -f "$FAKE_DIR/FAIL_IFB"; exit 1; fi
    touch "$FAKE_DIR/link.${1:-}"
    ;;
  "link del") rm -f "$FAKE_DIR/link.${1:-}" ;;
  "link set") : ;;
esac
exit 0
EOF

run_nl() {
  PATH="$BIN:$PATH" FAKE_DIR="$FAKE" NET_LIMIT_STATE_DIR="$NL_STATE_DIR" \
    NET_LIMIT_UNIT="$NL_UNIT" NET_LIMIT_BIN="$NL_BIN" \
    NET_LIMIT_SYSTEMCTL="$BIN/systemctl" bash "$NET_LIMIT" "$@"
}
run_icw() {
  PATH="$BIN:$PATH" FAKE_DIR="$FAKE" INITCWND_UNIT="$ICW_UNIT" \
    INITCWND_BIN="$ICW_BIN" INITCWND_SYSTEMCTL="$BIN/systemctl" \
    bash "$INITCWND" "$@"
}
reset_fake() {
  rm -rf "$FAKE" "$NL_STATE_DIR"
  mkdir -p "$FAKE"
}

echo "=== net-limit.sh (stub tc/ip) ==="
reset_fake
printf 'noqueue 0:\n' > "$FAKE/eth0.root"

assert_ok "apply egress 100M" run_nl apply --rate 100 --iface eth0
assert_eq "root qdisc is htb 1:" "htb 1:" "$(cat "$FAKE/eth0.root")"
assert_true "state records RATE=100" grep -qx 'RATE=100' "$NL_STATE_DIR/state"
assert_true "state records BURST=125" grep -qx 'BURST=125' "$NL_STATE_DIR/state"
assert_true "fq child has maxrate" grep -q '^qdisc fq 100: parent 1:10 .*maxrate 100mbit' "$FAKE/eth0.children"
assert_true "unit written with ExecStop" grep -q '^ExecStop=.* remove --keep-state' "$NL_UNIT"
assert_true "unit has no Restart (oneshot)" bash -c '! grep -q "^Restart" "$1"' _ "$NL_UNIT"
assert_true "unit enabled" grep -q 'enable net-limit.service' "$FAKE/systemctl.log"

assert_ok "apply with ingress 80M" run_nl apply --rate 100 --ingress 80 --iface eth0
assert_true "ingress qdisc present" test -f "$FAKE/eth0.ingress"
assert_true "ifb0 created" test -f "$FAKE/link.ifb0"
assert_true "state records INGRESS=80" grep -qx 'INGRESS=80' "$NL_STATE_DIR/state"

touch "$FAKE/FAIL_FILTER"
assert_fail "apply with failing ingress filter exits nonzero" run_nl apply --rate 50 --ingress 40 --iface eth0
assert_eq "failed re-apply restores old root htb 1:" "htb 1:" "$(cat "$FAKE/eth0.root")"
assert_true "failed re-apply keeps old state RATE=100" grep -qx 'RATE=100' "$NL_STATE_DIR/state"
assert_true "failed re-apply keeps old state INGRESS=80" grep -qx 'INGRESS=80' "$NL_STATE_DIR/state"
assert_true "failed re-apply restores old ingress hook" test -f "$FAKE/eth0.ingress"
assert_true "failed re-apply restores old ifb0" test -f "$FAKE/link.ifb0"
assert_true "status after failed re-apply still owned" bash -c '
  out=$(PATH="$1:$PATH" FAKE_DIR="$2" NET_LIMIT_STATE_DIR="$3" NET_LIMIT_UNIT="$4" NET_LIMIT_BIN="$5" NET_LIMIT_SYSTEMCTL="$1/systemctl" bash "$6" status 2>&1)
  printf "%s" "$out" | grep -q "所有权: 本脚本 htb 1:"
' _ "$BIN" "$FAKE" "$NL_STATE_DIR" "$NL_UNIT" "$NL_BIN" "$NET_LIMIT"

touch "$FAKE/FAIL_ENABLE"
assert_fail "apply with failing unit enable exits nonzero" run_nl apply --rate 60 --iface eth0
assert_eq "unit-enable failure restores old root htb 1:" "htb 1:" "$(cat "$FAKE/eth0.root")"
assert_true "unit-enable failure keeps old RATE=100" grep -qx 'RATE=100' "$NL_STATE_DIR/state"
assert_true "unit-enable failure keeps old INGRESS=80" grep -qx 'INGRESS=80' "$NL_STATE_DIR/state"
assert_true "unit-enable failure restores old ingress hook" test -f "$FAKE/eth0.ingress"

assert_ok "remove" run_nl remove
assert_eq "remove restores fq" "fq 8001:" "$(cat "$FAKE/eth0.root")"
assert_false "remove deletes state" test -e "$NL_STATE_DIR/state"
assert_false "remove deletes ifb0" test -f "$FAKE/link.ifb0"
assert_false "remove deletes ingress hook" test -f "$FAKE/eth0.ingress"
assert_true "remove logs systemctl disable" grep -q 'disable --now net-limit.service' "$FAKE/systemctl.log"

touch "$FAKE/FAIL_FILTER"
assert_fail "fresh apply with failing ingress leaves nothing" run_nl apply --rate 50 --ingress 40 --iface eth0
assert_false "fresh failure leaves no state" test -e "$NL_STATE_DIR/state"
assert_false "fresh failure leaves no ifb0" test -f "$FAKE/link.ifb0"
assert_false "fresh failure leaves no ingress" test -f "$FAKE/eth0.ingress"
assert_true "fresh failure leaves root non-htb" bash -c '! grep -q "^htb" "$1"' _ "$FAKE/eth0.root"

printf 'htb 5:\n' > "$FAKE/eth0.root"
assert_fail "apply refuses foreign htb without --force" run_nl apply --rate 50 --iface eth0
assert_eq "foreign htb untouched" "htb 5:" "$(cat "$FAKE/eth0.root")"
assert_fail "remove refuses without state" run_nl remove
assert_eq "foreign htb still untouched" "htb 5:" "$(cat "$FAKE/eth0.root")"
assert_ok "remove --force clears foreign htb" run_nl remove --force --iface eth0
assert_eq "remove --force restores fq" "fq 8001:" "$(cat "$FAKE/eth0.root")"

assert_ok "apply before stale-state test" run_nl apply --rate 70 --iface eth0
printf 'htb 7:\n' > "$FAKE/eth0.root"
out=$(run_nl remove 2>&1); rc=$?
assert_eq "stale-state remove exits 0" "0" "$rc"
assert_eq "stale-state remove keeps foreign root" "htb 7:" "$(cat "$FAKE/eth0.root")"
assert_false "stale-state remove deletes state" test -e "$NL_STATE_DIR/state"
assert_true "stale-state remove warns" bash -c 'printf "%s" "$1" | grep -q "不是本脚本的 htb"' _ "$out"

echo ""
echo "=== initcwnd-tune.sh (stub ip) ==="
reset_fake
printf 'default dev eth0\n' > "$FAKE/route4"
printf 'default dev eth0\n' > "$FAKE/route6"

assert_ok "apply sets v4/v6 initcwnd 32" run_icw apply
assert_true "v4 route has initcwnd/initrwnd 32" grep -q 'initcwnd 32 initrwnd 32' "$FAKE/route4"
assert_true "v6 route has initcwnd/initrwnd 32" grep -q 'initcwnd 32 initrwnd 32' "$FAKE/route6"
assert_true "unit written" test -f "$ICW_UNIT"
assert_true "unit enabled" grep -q 'enable initcwnd-tune.service' "$FAKE/systemctl.log"
assert_ok "check returns 0 after apply" run_icw check

out=$(run_icw status 2>&1); rc=$?
assert_eq "status exits 0 after apply" "0" "$rc"
assert_true "status shows OK for both families" bash -c 'printf "%s" "$1" | grep -c "\[OK\]"' _ "$out"

assert_ok "revert" run_icw revert
assert_true "revert removes initcwnd (v4)" bash -c '! grep -q initcwnd "$1"' _ "$FAKE/route4"
assert_true "revert removes initcwnd (v6)" bash -c '! grep -q initcwnd "$1"' _ "$FAKE/route6"
assert_false "revert removes unit" test -e "$ICW_UNIT"
assert_true "revert logs systemctl disable" grep -q 'disable --now initcwnd-tune.service' "$FAKE/systemctl.log"

touch "$FAKE/FAIL_ROUTE"
assert_fail "apply fails when route change fails" run_icw apply
rm -f "$FAKE/FAIL_ROUTE"
assert_true "failed route apply leaves no initcwnd" bash -c '! grep -q initcwnd "$1"' _ "$FAKE/route4"
assert_false "failed route apply writes no unit" test -e "$ICW_UNIT"

touch "$FAKE/FAIL_ENABLE"
assert_fail "apply fails when unit enable fails" run_icw apply
assert_true "unit-enable failure rolls back v4 route" bash -c '! grep -q initcwnd "$1"' _ "$FAKE/route4"
assert_true "unit-enable failure rolls back v6 route" bash -c '! grep -q initcwnd "$1"' _ "$FAKE/route6"
assert_false "unit-enable failure removes unit file" test -e "$ICW_UNIT"

echo ""
echo "=== Results: $passed/$total passed, $failed failed ==="
[[ $failed -eq 0 ]]
