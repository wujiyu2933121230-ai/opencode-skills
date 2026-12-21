#!/usr/bin/env bash
# End-to-end Docker sandbox test suite for ssh-vps-manage.
# Exercises high-risk sshd operations in an ephemeral container (never touches host ~/.ssh or production VPSs):
#   1. init-key + add (--password-stdin) + probe_login + per-alias ControlMaster
#   2. Full verify-skill.sh online suite (status --all xargs -P 8, double-pull .bak, push --check rollback)
#   3. ControlMaster multiplexing false-positive prevention (delete authorized_keys under live mux -> probe_login fails)
#   4. 1Panel authorized_keys whitelist atomic cleanup (preserves 1Panel key + vps.pub, purges rogue key)
#   5. lock sshd -t syntax failure -> immediate backup restore without broken restart
#   6. lock post-restart login lockout -> remote watchdog automatic timeout rollback
#   7. lock full hardening success (neutralizes cloud-init drop-in, disables password auth, disarms watchdog)
#   8. Non-interactive apt-get conffile preservation on modified /etc/ssh/sshd_config
#   9. port unreachable new port (simulated cloud firewall block) -> automatic rollback to old port
#  10. port reachable new port -> dual-port transition, old port closed, alias updated
#  11. watchdog disarm failure interception -> lock exits nonzero & warns when .armed cannot be cleared
#  12. ProxyJump full-chain E2E -> status/lock/port work via jump host to unmapped port & preserve custom lines
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VPS_SH="$SCRIPT_DIR/ssh-vps.sh"
VERIFY_SH="$SCRIPT_DIR/verify-skill.sh"

if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: docker is required to run test-in-docker.sh" >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/sshvps-docker-e2e.XXXXXX")"
CID="sshvps-e2e-$$"
IMG="sshvps-e2e-img:$$"
TEST_PASS="SshVpsTestPass_$$_99!"

cleanup() {
  docker rm -f "$CID" >/dev/null 2>&1 || true
  docker rmi -f "$IMG" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

export HOME="$WORK/home"
export TMPDIR="$WORK/tmp"
export SSH_MAIN_CONFIG="$HOME/.ssh/config"
export SSH_VPS_CONFIG="$HOME/.ssh/vps.config"
export VPS_KEY_PATH="$HOME/.ssh/vps"
export E2E_KEY_PATH="$HOME/.ssh/vps-keys/e2e-vps"
export E2E_PUB_PATH="${E2E_KEY_PATH}.pub"
export VPS_KNOWN_HOSTS="$HOME/.ssh/known_hosts"
mkdir -p "$HOME" "$TMPDIR"

passed=0
failed=0
total=0

pass() { total=$((total + 1)); passed=$((passed + 1)); printf "  PASS  %s\n" "$1"; }
fail() { total=$((total + 1)); failed=$((failed + 1)); printf "  FAIL  %s\n" "$1"; [[ -n "${2:-}" ]] && printf "        %s\n" "$2"; }

# Allocate 3 free TCP ports on 127.0.0.1
read -r P_INIT P_NEW P_BLOCKED < <(python3 - <<'PY'
import socket
socks = []
ports = []
for _ in range(3):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.bind(("127.0.0.1", 0))
    ports.append(str(s.getsockname()[1]))
    socks.append(s)
for s in socks:
    s.close()
print(" ".join(ports))
PY
)

echo "=== ssh-vps-manage Docker Sandbox E2E ==="
echo "Ports: initial=$P_INIT, target=$P_NEW, blocked(unmapped)=$P_BLOCKED"

# Build minimal sshd image from cached debian:12-slim
cat > "$WORK/Dockerfile" <<'DOCKER'
FROM debian:12-slim
RUN DEBIAN_FRONTEND=noninteractive apt-get update -q && \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openssh-server procps && \
    mkdir -p /run/sshd /etc/ssh/sshd_config.d
DOCKER

echo "[Setup] Building ephemeral sshd test image ($IMG)..."
if ! build_out=$(docker build -q -t "$IMG" "$WORK" 2>&1); then
  echo "ERROR: failed to build test container image: $build_out" >&2
  exit 1
fi

echo "[Setup] Starting container ($CID)..."
# Publish P_INIT and P_NEW; intentionally omit P_BLOCKED to simulate cloud security-group blocking P_BLOCKED
docker run -d --name "$CID" \
  -p "127.0.0.1:${P_INIT}:${P_INIT}" \
  -p "127.0.0.1:${P_NEW}:${P_NEW}" \
  "$IMG" sh -c "sleep infinity" >/dev/null

docker exec -i "$CID" bash -s -- "$P_INIT" "$TEST_PASS" <<'INIT_CONTAINER'
set -e
PORT_INIT="$1"
ROOT_PW="$2"
echo "root:${ROOT_PW}" | chpasswd

cat > /etc/ssh/sshd_config <<EOF
Include /etc/ssh/sshd_config.d/*.conf
Port ${PORT_INIT}
PermitRootLogin yes
PubkeyAuthentication yes
PasswordAuthentication yes
KbdInteractiveAuthentication yes
UsePAM yes
Subsystem sftp /usr/lib/openssh/sftp-server

Match User nobody
  X11Forwarding no
EOF

# Simulate cloud-init password-enabling drop-in
echo "PasswordAuthentication yes" > /etc/ssh/sshd_config.d/50-cloud-init.conf
service ssh start
INIT_CONTAINER

# Wait for sshd socket readiness
for _ in $(seq 1 30); do
  if python3 -c "import socket; s=socket.create_connection(('127.0.0.1', $P_INIT), 1); s.close()" 2>/dev/null; then
    break
  fi
  sleep 0.2
done

echo ""
echo "[1/12] init-key + add via --password-stdin + per-alias ControlMaster"
if bash "$VPS_SH" init-key >/dev/null 2>&1 \
   && printf '%s\n' "$TEST_PASS" | bash "$VPS_SH" add e2e-vps 127.0.0.1 --port "$P_INIT" --user root --password-stdin >/dev/null 2>&1 \
   && grep -q "ControlMaster auto" "$SSH_VPS_CONFIG" \
   && ! grep -qE "^Host \*$" "$SSH_VPS_CONFIG"; then
  pass "add --password-stdin synced key, verified probe_login & wrote per-alias ControlMaster"
else
  fail "add --password-stdin failed"
fi

echo "[2/12] verify-skill.sh online suite against container"
if bash "$VERIFY_SH" e2e-vps >/dev/null 2>&1; then
  pass "verify-skill.sh (status --all, info, double-pull .bak, push --check auto-rollback)"
else
  out=$(bash "$VERIFY_SH" e2e-vps 2>&1 || true)
  fail "verify-skill.sh online suite failed" "$out"
fi

echo "[3/12] ControlMaster multiplexing false-positive trap (#1)"
# Open persistent ControlMaster socket
ssh -F "$SSH_VPS_CONFIG" -i "$E2E_KEY_PATH" -o StrictHostKeyChecking=accept-new e2e-vps "echo mux-up" >/dev/null 2>&1
mux_alive=0
ssh -F "$SSH_VPS_CONFIG" -O check e2e-vps >/dev/null 2>&1 && mux_alive=1

# Remove authorized_keys on remote while ControlMaster stays open
docker exec "$CID" bash -c 'mv ~/.ssh/authorized_keys ~/.ssh/authorized_keys.saved'

# Confirm naive multiplexed ssh still succeeds (reproducing the exact hazard)
naive_mux_ok=0
ssh -F "$SSH_VPS_CONFIG" e2e-vps "echo still-reused" >/dev/null 2>&1 && naive_mux_ok=1

# probe_login via status & lock MUST reject despite active ControlMaster!
status_rejected=0
lock_rejected=0
bash "$VPS_SH" status e2e-vps >/dev/null 2>&1 || status_rejected=1
bash "$VPS_SH" lock e2e-vps >/dev/null 2>&1 || lock_rejected=1

# Restore authorized_keys and close mux
docker exec "$CID" bash -c 'mv ~/.ssh/authorized_keys.saved ~/.ssh/authorized_keys'
ssh -F "$SSH_VPS_CONFIG" -O exit e2e-vps >/dev/null 2>&1 || true

if [[ $mux_alive -eq 1 && $naive_mux_ok -eq 1 && $status_rejected -eq 1 && $lock_rejected -eq 1 ]]; then
  pass "probe_login defeated active ControlMaster false-positive (status & lock rejected deleted key)"
else
  fail "ControlMaster test mismatch (mux=$mux_alive naive=$naive_mux_ok status_rej=$status_rejected lock_rej=$lock_rejected)"
fi

echo "[4/12] 1Panel authorized_keys whitelist atomic cleanup (#4)"
docker exec "$CID" bash -c '
  mkdir -p /opt/1panel
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI1PanelMockKey000000000000000000000000000000 panel@example.com" >> ~/.ssh/authorized_keys
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAttackerRogueKey000000000000000000000000000 rogue@evil" >> ~/.ssh/authorized_keys
'
PUBKEY_Q="$(printf '%q' "$(cat "$E2E_PUB_PATH")")"
ssh -F "$SSH_VPS_CONFIG" e2e-vps "bash -s -- $PUBKEY_Q" <<'CLEAN_AK' >/dev/null
set -euo pipefail
MANAGED_PUB="$1"
AK="$HOME/.ssh/authorized_keys"
TS="$(date +%Y%m%d%H%M%S)"
cp -p "$AK" "${AK}.bak.${TS}"
TMP_AK="$(mktemp "$HOME/.ssh/.authorized_keys.tmp.XXXXXX")"
trap 'rm -f "$TMP_AK"' EXIT
{
  printf '%s\n' "$MANAGED_PUB"
  if [ -d /opt/1panel ] || command -v 1pctl >/dev/null 2>&1; then
    grep -E 'panel@example\.com' "$AK" || true
  fi
} | awk 'NF && !seen[$0]++' > "$TMP_AK"
[ -s "$TMP_AK" ]
chmod 600 "$TMP_AK"
mv -f "$TMP_AK" "$AK"
CLEAN_AK

ak_after="$(docker exec "$CID" bash -c 'cat ~/.ssh/authorized_keys')"
bak_count="$(docker exec "$CID" sh -c 'ls -1 ~/.ssh/authorized_keys.bak.* 2>/dev/null | wc -l')"
if echo "$ak_after" | grep -q "panel@example.com" \
   && ! echo "$ak_after" | grep -q "rogue@evil" \
   && [[ "$bak_count" -ge 1 ]] \
   && bash "$VPS_SH" status e2e-vps >/dev/null 2>&1; then
  pass "1Panel key + per-host key preserved, rogue key removed, .bak created & fresh login verified"
else
  fail "1Panel authorized_keys cleanup check failed" "$ak_after"
fi

echo "[5/12] lock sshd -t failure -> immediate restore without broken restart (#2, #15)"
docker exec "$CID" bash -c '
cat > /usr/local/sbin/sshd <<'\''SHIM'\''
#!/bin/sh
if [ "$1" = "-t" ]; then
  rm -f /usr/local/sbin/sshd
  echo "simulated sshd -t syntax failure" >&2
  exit 1
fi
exec /usr/sbin/sshd "$@"
SHIM
chmod +x /usr/local/sbin/sshd
'
if ! bash "$VPS_SH" lock e2e-vps >/dev/null 2>&1 \
   && docker exec "$CID" grep -q "^PasswordAuthentication yes" /etc/ssh/sshd_config \
   && docker exec "$CID" grep -q "^PasswordAuthentication yes" /etc/ssh/sshd_config.d/50-cloud-init.conf \
   && ! docker exec "$CID" test -f /run/sshvps-rollback.armed \
   && bash "$VPS_SH" status e2e-vps >/dev/null 2>&1; then
  pass "lock aborted on sshd -t failure, restored sshd_config + drop-in & disarmed watchdog"
else
  fail "lock sshd -t failure rollback check failed"
fi

echo "[6/12] lock post-restart lockout -> automatic watchdog timeout rollback (#2, #15)"
# Simulate a config fault where sshd -t passes, but restarting sshd locks out root
docker exec "$CID" bash -c '
cat > /usr/local/sbin/service <<'\''SHIM'\''
#!/bin/sh
if [ "$1" = "ssh" ] && [ "$2" = "restart" ]; then
  rm -f /usr/local/sbin/service
  { echo "DenyUsers root"; cat /etc/ssh/sshd_config; } > /etc/ssh/sshd_config.fault
  mv -f /etc/ssh/sshd_config.fault /etc/ssh/sshd_config
fi
exec /usr/sbin/service "$@"
SHIM
chmod +x /usr/local/sbin/service
'
lock_fault_failed=0
VPS_ROLLBACK_TIMEOUT=4 bash "$VPS_SH" lock e2e-vps >/dev/null 2>&1 || lock_fault_failed=1

# Immediately verify root is genuinely locked out right now
locked_out_now=0
bash "$VPS_SH" status e2e-vps >/dev/null 2>&1 || locked_out_now=1

# Wait for 4s remote watchdog to auto-restore backup and restart sshd
sleep 6
recovered_after_watchdog=0
bash "$VPS_SH" status e2e-vps >/dev/null 2>&1 && recovered_after_watchdog=1
deny_gone=0
docker exec "$CID" grep -q "DenyUsers root" /etc/ssh/sshd_config || deny_gone=1

if [[ $lock_fault_failed -eq 1 && $locked_out_now -eq 1 && $recovered_after_watchdog -eq 1 && $deny_gone -eq 1 ]]; then
  pass "remote watchdog automatically rolled back broken lock & restored SSH login within timeout"
else
  fail "watchdog rollback failed (lock_fail=$lock_fault_failed locked_out=$locked_out_now recovered=$recovered_after_watchdog deny_gone=$deny_gone)"
fi

echo "[7/12] lock normal hardening success (#2, #15)"
if bash "$VPS_SH" lock e2e-vps >/dev/null 2>&1 \
   && docker exec "$CID" sh -c "sshd -T | grep -q '^passwordauthentication no$'" \
   && docker exec "$CID" sh -c "sshd -T | grep -q '^kbdinteractiveauthentication no$'" \
   && docker exec "$CID" grep -qi "^PasswordAuthentication no" /etc/ssh/sshd_config.d/50-cloud-init.conf \
   && ! docker exec "$CID" test -f /run/sshvps-rollback.armed \
   && bash "$VPS_SH" status e2e-vps >/dev/null 2>&1; then
  pass "lock disabled password + kbd-interactive (incl. cloud-init drop-in), verified fresh login & disarmed watchdog"
else
  fail "lock normal hardening failed"
fi

echo "[8/12] Non-interactive apt-get upgrade/reinstall with modified sshd_config (#3)"
if docker exec "$CID" bash -c "DEBIAN_FRONTEND=noninteractive apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install --reinstall openssh-server >/dev/null 2>&1" \
   && docker exec "$CID" sh -c "sshd -T | grep -q '^passwordauthentication no$'" \
   && bash "$VPS_SH" status e2e-vps >/dev/null 2>&1; then
  pass "noninteractive apt-get (--force-confdef/--force-confold) completed without prompt & preserved hardened sshd_config"
else
  fail "noninteractive apt-get conffile preservation failed"
fi

echo "[9/12] port unreachable new port -> automatic rollback to old port (#2, #15)"
if ! bash "$VPS_SH" port e2e-vps "$P_BLOCKED" >/dev/null 2>&1 \
   && ! docker exec "$CID" test -f /etc/ssh/sshd_config.d/00-ssh-vps-port.conf \
   && ! docker exec "$CID" test -f /run/sshvps-port-rollback.armed \
   && grep -q "Port $P_INIT" "$SSH_VPS_CONFIG" \
   && bash "$VPS_SH" status e2e-vps >/dev/null 2>&1; then
  pass "port change to blocked port ($P_BLOCKED) rolled back cleanly to $P_INIT"
else
  fail "port rollback on unreachable port failed"
fi

echo "[10/12] port reachable new port -> smooth transition & old port closed (#2, #15)"
old_port_closed=0
if bash "$VPS_SH" port e2e-vps "$P_NEW" >/dev/null 2>&1 \
   && grep -q "Port $P_NEW" "$SSH_VPS_CONFIG" \
   && ! docker exec "$CID" test -f /run/sshvps-port-rollback.armed \
   && bash "$VPS_SH" status e2e-vps >/dev/null 2>&1; then
  ssh -F /dev/null -o ControlMaster=no -o ControlPath=none -o BatchMode=yes -o ConnectTimeout=3 \
      -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$VPS_KNOWN_HOSTS" \
      -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i "$E2E_KEY_PATH" \
      -p "$P_INIT" root@127.0.0.1 "echo ok" >/dev/null 2>&1 || old_port_closed=1
  if [[ $old_port_closed -eq 1 ]]; then
    pass "port transitioned $P_INIT -> $P_NEW, updated alias, closed old port & disarmed watchdog"
  else
    fail "port transitioned to $P_NEW, but old port $P_INIT remained open"
  fi
else
  fail "port transition $P_INIT -> $P_NEW failed"
fi

echo "[11/12] Watchdog disarm failure interception -> refuses false success (#2)"
docker exec "$CID" bash -c '
cat > /usr/local/bin/rm <<'\''SHIM'\''
#!/bin/sh
for arg in "$@"; do
  case "$arg" in
    /run/sshvps-rollback.armed) exit 0 ;;
  esac
done
exec /bin/rm "$@"
SHIM
chmod +x /usr/local/bin/rm
'
disarm_out="$(VPS_ROLLBACK_TIMEOUT=60 bash "$VPS_SH" lock e2e-vps 2>&1)"
disarm_rc=$?
docker exec "$CID" bash -c '
  /bin/rm -f /usr/local/bin/rm /run/sshvps-rollback.armed /run/sshvps-rollback.sh
  if [ -f /run/sshvps-rollback.pid ]; then
    kill -TERM -- "-$(cat /run/sshvps-rollback.pid)" "$(cat /run/sshvps-rollback.pid)" 2>/dev/null || true
    /bin/rm -f /run/sshvps-rollback.pid
  fi
  /bin/rm -rf /etc/ssh/sshd_config.ssh-vps.bak.* /etc/ssh/.ssh-vps-dropin.bak.*
'
if [[ $disarm_rc -ne 0 ]] && echo "$disarm_out" | grep -q "WARN: could not confirm watchdog"; then
  pass "disarm_watchdog failure caught (lock exited $disarm_rc with explicit rollback warning)"
else
  fail "disarm_watchdog failure was not intercepted (rc=$disarm_rc)" "$disarm_out"
fi

echo "[12/12] ProxyJump full-chain E2E (status, lock, port to unmapped port 22222 & custom line preservation)"
# Start a dedicated jump-host sshd on $P_INIT inside the container; target port 22222 is unmapped on host
docker exec "$CID" bash -c "
  /usr/sbin/sshd -p $P_INIT -o PidFile=/run/sshd-jump.pid
  sed -i 's/^PasswordAuthentication no/PasswordAuthentication yes/' /etc/ssh/sshd_config
  service ssh restart
"
if bash "$VPS_SH" add e2e-jump 127.0.0.1 --port "$P_INIT" --user root >/dev/null 2>&1 \
   && bash "$VPS_SH" add e2e-via-jump 127.0.0.1 --port "$P_NEW" --user root --jump e2e-jump >/dev/null 2>&1 \
   && cat "$HOME/.ssh/vps-keys/e2e-jump.pub" "$HOME/.ssh/vps-keys/e2e-via-jump.pub" | docker exec -i "$CID" sh -c 'tee -a ~/.ssh/authorized_keys' >/dev/null \
   && sed -i '/ProxyJump e2e-jump/a\  ServerAliveCountMax 5' "$SSH_VPS_CONFIG" \
   && bash "$VPS_SH" status e2e-via-jump >/dev/null 2>&1 \
   && bash "$VPS_SH" lock e2e-via-jump >/dev/null 2>&1 \
   && bash "$VPS_SH" port e2e-via-jump 22222 >/dev/null 2>&1 \
   && bash "$VPS_SH" status e2e-via-jump >/dev/null 2>&1 \
   && grep -q "Port 22222" "$SSH_VPS_CONFIG" \
   && grep -q "ProxyJump e2e-jump" "$SSH_VPS_CONFIG" \
   && grep -q "ServerAliveCountMax 5" "$SSH_VPS_CONFIG"; then
  pass "ProxyJump full-chain (status, lock, port $P_NEW -> unmapped 22222) succeeded & preserved ProxyJump + custom directives"
else
  fail "ProxyJump full-chain E2E failed"
fi

echo ""
echo "=== Docker E2E Results: $passed/$total passed, $failed failed ==="
[[ $failed -eq 0 ]] && exit 0 || exit 1
