#!/usr/bin/env bash
# Functional verification of ssh-vps-manage skill.
# Safe by default: omitting [test-alias] runs ONLY isolated offline tests (never touches ~/.ssh/vps.config or production hosts).
# Usage:
#   bash scripts/verify-skill.sh                # Offline unit & migration tests only
#   bash scripts/verify-skill.sh <test-alias>   # Offline tests + online read/pull/push-rollback tests against <test-alias>
#   bash scripts/verify-skill.sh --docker       # Offline tests + full Docker sandbox E2E suite (lock/port/watchdog/mux)
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VPS_SH="$SCRIPT_DIR/ssh-vps.sh"
VPS_RUN="$SCRIPT_DIR/ssh-vps-run.sh"
VPS_DOCKER_TEST="$SCRIPT_DIR/test-in-docker.sh"

passed=0
failed=0
total=0

assert_ok() {
  local name="$1"; shift
  total=$((total + 1))
  local output
  output=$("$@" 2>&1)
  if [[ $? -eq 0 ]]; then
    printf "  PASS  %s\n" "$name"
    passed=$((passed + 1))
  else
    printf "  FAIL  %s\n" "$name"
    printf "        %s\n" "$output" | head -4
    failed=$((failed + 1))
  fi
}

assert_fail() {
  local name="$1"; shift
  total=$((total + 1))
  local output
  output=$("$@" 2>&1)
  if [[ $? -ne 0 ]]; then
    printf "  PASS  %s\n" "$name"
    passed=$((passed + 1))
  else
    printf "  FAIL  %s (expected nonzero exit)\n" "$name"
    failed=$((failed + 1))
  fi
}

assert_output_contains() {
  local name="$1" pattern="$2"; shift 2
  total=$((total + 1))
  local output
  output=$("$@" 2>&1)
  if echo "$output" | grep -qE "$pattern"; then
    printf "  PASS  %s\n" "$name"
    passed=$((passed + 1))
  else
    printf "  FAIL  %s (pattern '%s' not found)\n" "$name" "$pattern"
    printf "        got: %s\n" "$(echo "$output" | head -3)"
    failed=$((failed + 1))
  fi
}

MODE="${1:-}"
echo "=== ssh-vps-manage verification ==="

# --- 1. Isolated Offline Tests (zero network, zero touch on live ~/.ssh) ---
echo ""
echo "[Offline unit & config tests]"

OFFLINE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sshvps-offline.XXXXXX")"
cleanup_offline() {
  rm -rf "$OFFLINE_DIR"
}
trap cleanup_offline EXIT

assert_ok "syntax: ssh-vps.sh"       bash -n "$VPS_SH"
assert_ok "syntax: ssh-vps-run.sh"   bash -n "$VPS_RUN"
assert_ok "syntax: verify-skill.sh"  bash -n "$0"
for vps_extra in net-limit.sh initcwnd-tune.sh; do
  if [[ -f "$SCRIPT_DIR/$vps_extra" ]]; then
    assert_ok "syntax: $vps_extra" bash -n "$SCRIPT_DIR/$vps_extra"
  fi
done
if [[ -f "$VPS_DOCKER_TEST" ]]; then
  assert_ok "syntax: test-in-docker.sh" bash -n "$VPS_DOCKER_TEST"
fi

(
  export HOME="$OFFLINE_DIR/home"
  export SSH_MAIN_CONFIG="$HOME/.ssh/config"
  export SSH_VPS_CONFIG="$HOME/.ssh/vps.config"
  export VPS_KEY_PATH="$HOME/.ssh/vps"
  mkdir -p "$HOME"

  bash "$VPS_SH" help >/dev/null &&
  bash "$VPS_SH" init-key >/dev/null &&
  [[ -f "$VPS_KEY_PATH" && -f "${VPS_KEY_PATH}.pub" ]] &&
  bash "$VPS_SH" add demo-node 198.51.100.10 --user root --port 2222 >/dev/null &&
  grep -q "ControlMaster auto" "$SSH_VPS_CONFIG" &&
  ! grep -qE "^Host \*$" "$SSH_VPS_CONFIG" &&
  [[ -f "$HOME/.ssh/vps-keys/demo-node" && -f "$HOME/.ssh/vps-keys/demo-node.pub" ]] &&
  grep -qE "IdentityFile .*\.ssh/vps-keys/demo-node$" "$SSH_VPS_CONFIG"
)
if [[ $? -eq 0 ]]; then
  total=$((total + 1)); passed=$((passed + 1))
  printf "  PASS  isolated init-key + add (per-host key, per-alias ControlMaster, no Host *)\n"
else
  total=$((total + 1)); failed=$((failed + 1))
  printf "  FAIL  isolated init-key + add\n"
fi

assert_ok "random high port range (20000-29999, exclusions)" env HOME="$OFFLINE_DIR/home" SSH_VPS_NO_MAIN=1 \
  bash -c '
    source "$1" || exit 1
    for _ in $(seq 1 200); do
      p=$(random_high_port) || exit 1
      [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 20000 && p <= 29999 )) || { echo "bad:$p"; exit 1; }
      case "$p" in 20000|2222|2375|2376|2379|2380|25565|27017) echo "excluded:$p"; exit 1 ;; esac
    done
  ' _ "$VPS_SH"

# Test ProxyJump (--jump) & custom directive preservation across alias updates
(
  export HOME="$OFFLINE_DIR/home"
  export SSH_MAIN_CONFIG="$HOME/.ssh/config"
  export SSH_VPS_CONFIG="$HOME/.ssh/vps.config"
  export VPS_KEY_PATH="$HOME/.ssh/vps"

  bash "$VPS_SH" add jump-child 198.51.100.20 --user root --port 22 --jump demo-node >/dev/null &&
  sed -i '/ProxyJump demo-node/a\  LocalForward 18080 127.0.0.1:8080' "$SSH_VPS_CONFIG" &&
  bash "$VPS_SH" add jump-child 198.51.100.20 --user root --port 2222 >/dev/null &&
  grep -q "Port 2222" "$SSH_VPS_CONFIG" &&
  grep -q "ProxyJump demo-node" "$SSH_VPS_CONFIG" &&
  grep -q "LocalForward 18080 127.0.0.1:8080" "$SSH_VPS_CONFIG" &&
  bash "$VPS_SH" rm jump-child >/dev/null
)
if [[ $? -eq 0 ]]; then
  total=$((total + 1)); passed=$((passed + 1))
  printf "  PASS  add --jump & custom directives preserved across alias updates\n"
else
  total=$((total + 1)); failed=$((failed + 1))
  printf "  FAIL  add --jump & custom directives preservation\n"
fi

# Test legacy Host * migration
cat > "$OFFLINE_DIR/legacy_vps.config" <<'EOF'
# Global VPS connection multiplexing (ControlMaster)
Host *
  ControlMaster auto
  ControlPath ~/.ssh/sockets/%r@%h:%p
  ControlPersist 10m

Host custom-git
  HostName github.com
  User git

# SSH_VPS_MANAGE BEGIN old-node
Host old-node
  HostName 203.0.113.5
  User root
  Port 2222
  IdentityFile ~/.ssh/vps
  IdentitiesOnly yes
  IdentityAgent /dev/null
  AddKeysToAgent yes
  ServerAliveInterval 30
# SSH_VPS_MANAGE END old-node
EOF

(
  export HOME="$OFFLINE_DIR/home"
  export SSH_MAIN_CONFIG="$HOME/.ssh/config"
  export SSH_VPS_CONFIG="$OFFLINE_DIR/legacy_vps.config"
  bash "$VPS_SH" migrate >/dev/null &&
  ! grep -qE "^Host \*$" "$SSH_VPS_CONFIG" &&
  grep -q "Host custom-git" "$SSH_VPS_CONFIG" &&
  grep -q "ControlMaster auto" "$SSH_VPS_CONFIG"
)
if [[ $? -eq 0 ]]; then
  total=$((total + 1)); passed=$((passed + 1))
  printf "  PASS  migrate strips legacy Host * and backfills per-alias ControlMaster\n"
else
  total=$((total + 1)); failed=$((failed + 1))
  printf "  FAIL  migrate legacy Host * config\n"
fi

assert_output_contains "list alias" "demo-node" env \
  HOME="$OFFLINE_DIR/home" SSH_MAIN_CONFIG="$OFFLINE_DIR/home/.ssh/config" \
  SSH_VPS_CONFIG="$OFFLINE_DIR/home/.ssh/vps.config" VPS_KEY_PATH="$OFFLINE_DIR/home/.ssh/vps" \
  bash "$VPS_SH" list

assert_fail "reject non-ASCII alias" env \
  HOME="$OFFLINE_DIR/home" SSH_VPS_CONFIG="$OFFLINE_DIR/home/.ssh/vps.config" \
  bash "$VPS_SH" add "中文别名" 198.51.100.11

assert_fail "reject invalid port" env \
  HOME="$OFFLINE_DIR/home" SSH_VPS_CONFIG="$OFFLINE_DIR/home/.ssh/vps.config" \
  bash "$VPS_SH" add bad-port 198.51.100.11 --port 70000

assert_fail "pull missing args" env \
  HOME="$OFFLINE_DIR/home" SSH_VPS_CONFIG="$OFFLINE_DIR/home/.ssh/vps.config" \
  bash "$VPS_SH" pull

assert_fail "push missing args" env \
  HOME="$OFFLINE_DIR/home" SSH_VPS_CONFIG="$OFFLINE_DIR/home/.ssh/vps.config" \
  bash "$VPS_SH" push

assert_fail "push missing local file" env \
  HOME="$OFFLINE_DIR/home" SSH_VPS_CONFIG="$OFFLINE_DIR/home/.ssh/vps.config" \
  bash "$VPS_SH" push demo-node /nonexistent/file.txt /tmp/x

assert_ok "rm alias" env \
  HOME="$OFFLINE_DIR/home" SSH_VPS_CONFIG="$OFFLINE_DIR/home/.ssh/vps.config" \
  bash "$VPS_SH" rm demo-node

# net-limit.sh: no state file -> remove must refuse (never touch someone else's root qdisc)
nl_root() { if [[ "$(id -u)" -eq 0 ]]; then "$@"; else sudo -n "$@"; fi; }
if [[ "$(id -u)" -eq 0 ]] || { command -v sudo >/dev/null 2>&1 && sudo -n true >/dev/null 2>&1; }; then
  NL_TMP="$OFFLINE_DIR/net-limit"
  mkdir -p "$NL_TMP/state" "$NL_TMP/bin"
  NL_LOG="$NL_TMP/systemctl.log"
  cat > "$NL_TMP/bin/systemctl" <<EOF
#!/usr/bin/env bash
echo "systemctl \$*" >> "$NL_LOG"
exit 0
EOF
  chmod +x "$NL_TMP/bin/systemctl"
  assert_fail "net-limit remove refuses without state" nl_root env \
    NET_LIMIT_STATE_DIR="$NL_TMP/state" NET_LIMIT_UNIT="$NL_TMP/net-limit.service" \
    NET_LIMIT_BIN="$NL_TMP/net-limit.sh" NET_LIMIT_SYSTEMCTL="$NL_TMP/bin/systemctl" \
    bash "$SCRIPT_DIR/net-limit.sh" remove
else
  echo "  SKIP  net-limit remove guard (needs root or passwordless sudo)"
fi

# --- 2. Optional Docker Sandbox Mode ---
if [[ "$MODE" == "--docker" ]]; then
  echo ""
  echo "[Delegating to Docker sandbox E2E suite]"
  if [[ $failed -ne 0 ]]; then
    echo "Offline tests failed; aborting before Docker suite." >&2
    exit 1
  fi
  bash "$VPS_DOCKER_TEST"
  exit $?
fi

# --- 3. Optional Online Tests (ONLY when explicit alias is provided) ---
if [[ -z "$MODE" ]]; then
  echo ""
  echo "Note: No test-alias specified — skipped live SSH tests to protect production hosts."
  echo "      Run 'bash $0 --docker' for full container sandbox verification."
  echo ""
  echo "=== Results: $passed/$total passed, $failed failed ==="
  [[ $failed -eq 0 ]] && exit 0 || exit 1
fi

ALIAS="$MODE"
echo ""
echo "[Online tests -- $ALIAS]"
assert_ok "status single"       bash "$VPS_SH" status "$ALIAS"
assert_output_contains "status --all" "online" bash "$VPS_SH" status --all
assert_ok "info"                bash "$VPS_SH" info "$ALIAS"
assert_ok "connect uptime"      bash "$VPS_SH" connect "$ALIAS" "uptime"

VERIFY_TMP="$(mktemp -d "${TMPDIR:-/tmp}/sshvps-online.XXXXXX")"
REMOTE_SEED="/tmp/sshvps-verify-seed-$$.txt"
REMOTE_NEW="/tmp/sshvps-verify-new-$$.txt"

bash "$VPS_SH" connect "$ALIAS" "printf 'baseline-v1\n' > '$REMOTE_SEED'" >/dev/null 2>&1

# Pull #1 -> creates .bak
assert_ok "pull initial" bash "$VPS_SH" pull "$ALIAS" "$REMOTE_SEED" "$VERIFY_TMP/seed.txt"
total=$((total + 1))
if [[ -f "$VERIFY_TMP/seed.txt.bak" ]] && [[ "$(cat "$VERIFY_TMP/seed.txt.bak")" == "baseline-v1" ]]; then
  printf "  PASS  pull .bak created with baseline-v1\n"; passed=$((passed + 1))
else
  printf "  FAIL  pull .bak missing or wrong content\n"; failed=$((failed + 1))
fi

# Mutate remote to v2, then Pull #2 -> original .bak MUST stay baseline-v1
bash "$VPS_SH" connect "$ALIAS" "printf 'mutated-v2\n' > '$REMOTE_SEED'" >/dev/null 2>&1
assert_ok "pull second time" bash "$VPS_SH" pull "$ALIAS" "$REMOTE_SEED" "$VERIFY_TMP/seed.txt"
total=$((total + 1))
if [[ "$(cat "$VERIFY_TMP/seed.txt")" == "mutated-v2" ]] && [[ "$(cat "$VERIFY_TMP/seed.txt.bak")" == "baseline-v1" ]]; then
  printf "  PASS  second pull preserved original .bak baseline\n"; passed=$((passed + 1))
else
  printf "  FAIL  second pull overwrote original .bak\n"; failed=$((failed + 1))
fi

# Push + --check ok
printf 'good-v3\n' > "$VERIFY_TMP/good.txt"
assert_ok "push + check ok" bash "$VPS_SH" push "$ALIAS" "$VERIFY_TMP/good.txt" "$REMOTE_SEED" --check "grep -q good-v3 '$REMOTE_SEED'"

# Push + --check fail on EXISTING remote file -> must auto-restore good-v3!
printf 'corrupted-v4\n' > "$VERIFY_TMP/bad.txt"
assert_fail "push + check fail exits nonzero" bash "$VPS_SH" push "$ALIAS" "$VERIFY_TMP/bad.txt" "$REMOTE_SEED" --check "false"
REMOTE_AFTER_FAIL="$(bash "$VPS_SH" connect "$ALIAS" "cat '$REMOTE_SEED'" 2>/dev/null || true)"
total=$((total + 1))
if [[ "$REMOTE_AFTER_FAIL" == "good-v3" ]]; then
  printf "  PASS  push --check fail auto-restored existing remote file\n"; passed=$((passed + 1))
else
  printf "  FAIL  push --check fail left remote content as '%s' (expected 'good-v3')\n" "$REMOTE_AFTER_FAIL"; failed=$((failed + 1))
fi

# Push + --check fail on NEW remote file -> must remove invalid new file
assert_fail "push new file + check fail" bash "$VPS_SH" push "$ALIAS" "$VERIFY_TMP/bad.txt" "$REMOTE_NEW" --check "false"
assert_fail "invalid new file removed on remote" bash "$VPS_SH" connect "$ALIAS" "test -e '$REMOTE_NEW'"

# Pull nonexistent remote
assert_fail "pull nonexistent remote" bash "$VPS_SH" pull "$ALIAS" "/nonexistent/no-such-file-$$.txt"

# ssh-vps-run.sh multi-line script
assert_output_contains "ssh-vps-run.sh multi-line" "run-helper-ok" bash "$VPS_RUN" "$ALIAS" <<'REMOTE'
set -euo pipefail
X="run-helper"
echo "${X}-ok"
REMOTE

# Cleanup remote & local temp
bash "$VPS_SH" connect "$ALIAS" "rm -f '$REMOTE_SEED' '$REMOTE_SEED'.bak.* '$REMOTE_NEW'" >/dev/null 2>&1 || true
rm -rf "$VERIFY_TMP"

echo ""
echo "=== Results: $passed/$total passed, $failed failed ==="
[[ $failed -eq 0 ]] && exit 0 || exit 1
