#!/usr/bin/env bash
set -uo pipefail

# /ssh_vps_manage
# Unified SSH VPS fleet manager: ~/.ssh/vps.config + per-host keys ~/.ssh/vps-keys/<alias> (legacy ~/.ssh/vps supported)

SCRIPT_NAME="$(basename "$0")"
SSH_MAIN_CONFIG="${SSH_MAIN_CONFIG:-$HOME/.ssh/config}"
SSH_CONFIG="${SSH_VPS_CONFIG:-$HOME/.ssh/vps.config}"
LEGACY_KEY_PATH="${VPS_KEY_PATH:-$HOME/.ssh/vps}"
KEYS_DIR="${VPS_KEYS_DIR:-$HOME/.ssh/vps-keys}"
KEY_PATH="$LEGACY_KEY_PATH"
PUB_KEY_PATH="${VPS_PUBLIC_KEY_PATH:-${KEY_PATH}.pub}"
KNOWN_HOSTS_FILE="${VPS_KNOWN_HOSTS:-}"
CONTROL_PATH_PATTERN="${VPS_CONTROL_PATH:-~/.ssh/sockets/%r@%h:%p}"
MANAGER_TAG="# SSH_VPS_MANAGE"
DEFAULT_USER="${VPS_DEFAULT_USER:-root}"
DEFAULT_PORT="${VPS_DEFAULT_PORT:-22}"
# 'port' 命令省略端口时在 20000-29999 随机生成（避开 32768+ 临时端口池、K8s NodePort 30000-32767 与常见服务端口；VPS_HARDEN_PORT 可覆盖，或命令行显式指定）
# 'lock' / 'port' 远端自动回滚超时秒数（默认 180 秒）
ROLLBACK_TIMEOUT="${VPS_ROLLBACK_TIMEOUT:-180}"

usage() {
  cat <<EOF
Usage:
  $SCRIPT_NAME init-key
  $SCRIPT_NAME add <alias> <host> [--user <user>] [--port <port>] [--jump <jump>] [--password-stdin|--password <pw>]
  $SCRIPT_NAME rm <alias>
  $SCRIPT_NAME list
  $SCRIPT_NAME migrate
  $SCRIPT_NAME sync-key <alias|host> [--user <user>] [--port <port>] [--jump <jump>] [--password-stdin|--password <pw>]
  $SCRIPT_NAME connect <alias|host[:port]|user@host[:port]> [remote-command...]
  $SCRIPT_NAME lock <alias>
  $SCRIPT_NAME port <alias> [newport]
  $SCRIPT_NAME status [alias|--all]
  $SCRIPT_NAME info <alias>
  $SCRIPT_NAME pull <alias> <remote_path> [local_path]
  $SCRIPT_NAME push <alias> <local_path> <remote_path> [--check '<cmd>']
  $SCRIPT_NAME help

Notes:
  - Legacy key (existing aliases): ${LEGACY_KEY_PATH}   (override: VPS_KEY_PATH)
  - Per-host keys (new aliases): ${KEYS_DIR}/<alias>   (override: VPS_KEYS_DIR)
  - Default user: ${DEFAULT_USER}   (override: VPS_DEFAULT_USER)
  - Connect port default: ${DEFAULT_PORT}   (override: VPS_DEFAULT_PORT, or per-alias --port)
  - 'port' target: omit newport -> random high port 20000-29999 (excludes common service ports and 30000-32767; override VPS_HARDEN_PORT or pass explicit newport)
  - Rollback watchdog timeout: ${ROLLBACK_TIMEOUT}s   (override: VPS_ROLLBACK_TIMEOUT)
  - Password should come from --password-stdin or \$VPS_SSH_PASSWORD (avoids ps/history exposure; --password kept for compatibility)
  - Managed entries are written into ${SSH_CONFIG} (main file: ${SSH_MAIN_CONFIG}) with per-alias ControlMaster
  - Managed blocks always include IdentityAgent=/dev/null and preserve custom directives (e.g. ProxyJump) on update
EOF
}

ensure_keypair() {
  if [[ ! -f "$KEY_PATH" ]]; then
    echo "Key not found: $KEY_PATH" >&2
    exit 1
  fi
  chmod 600 "$KEY_PATH" || true

  if [[ ! -f "$PUB_KEY_PATH" ]]; then
    ssh-keygen -y -f "$KEY_PATH" > "$PUB_KEY_PATH"
  fi
  chmod 644 "$PUB_KEY_PATH" || true
}

use_alias_key() {
  local alias="$1"
  if [[ -f "$KEYS_DIR/$alias" ]]; then
    KEY_PATH="$KEYS_DIR/$alias"
    PUB_KEY_PATH="${KEY_PATH}.pub"
  else
    KEY_PATH="$LEGACY_KEY_PATH"
    PUB_KEY_PATH="${VPS_PUBLIC_KEY_PATH:-${KEY_PATH}.pub}"
  fi
  ensure_keypair
}

new_alias_keypair() {
  local alias="$1"
  local dest="$KEYS_DIR/$alias"
  mkdir -p "$KEYS_DIR"
  chmod 700 "$KEYS_DIR" 2>/dev/null || true
  if [[ ! -f "$dest" ]]; then
    ssh-keygen -t ed25519 -f "$dest" -N "" -C "vps-${alias}-$(date +%Y%m%d)" >/dev/null || return 1
    chmod 600 "$dest" 2>/dev/null || true
    chmod 644 "${dest}.pub" 2>/dev/null || true
    echo "Generated per-host key: $dest" >&2
  fi
  KEY_PATH="$dest"
  PUB_KEY_PATH="${dest}.pub"
  ensure_keypair
}

PYTHON_BIN=""
# 选一个真正能跑的 Python：Windows 的 python3 常是应用商店占位 stub（command -v 能过但执行即失败）
python_bin() {
  if [[ -n "$PYTHON_BIN" ]]; then printf '%s' "$PYTHON_BIN"; return 0; fi
  local c
  for c in python3 python; do
    if command -v "$c" >/dev/null 2>&1 && "$c" -c 'print(1)' >/dev/null 2>&1; then
      PYTHON_BIN="$c"; printf '%s' "$PYTHON_BIN"; return 0
    fi
  done
  return 1
}

random_high_port() {
  # 20000-29999：避开 32768+ 临时端口池、K8s NodePort 30000-32767，以及区间内常见服务端口
  # 有可用 Python 就用它取随机；没有则退回 bash $RANDOM（绝不无限循环）
  local p="" py try
  for try in 1 2 3 4 5 6 7 8 9 10; do
    p=""
    if py="$(python_bin)"; then
      p=$("$py" -c 'import random; print(random.randint(20000, 29999))' 2>/dev/null) || p=""
    fi
    if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 20000 ] || [ "$p" -gt 29999 ]; then
      p=$(( 20000 + (RANDOM % 10000) ))
    fi
    case "$p" in
      20000|2222|2375|2376|2379|2380|25565|27017) continue ;;
    esac
    printf '%s' "$p"
    return 0
  done
  printf '%s' 29022
}

# 把别名块里的 ProxyJump 值翻译成无复用的 ProxyCommand（适配 -F /dev/null 探针与直连改配置）。
# 支持 "jumpA" / "user@host:port" / "host:port" / "jumpA,jumpB"。
proxy_cmd_for_jump() {
  local jump="${1:-}"
  [[ -z "$jump" || "${jump,,}" == "none" ]] && return 0
  local last="${jump##*,}" rest=""
  [[ "$jump" == *,* ]] && rest="${jump%,*}"
  local j_dest="$last" j_port=""
  if [[ "$last" =~ ^(\[[^]]+\]|[^:]+):([0-9]{1,5})$ ]]; then
    j_dest="${BASH_REMATCH[1]}"
    j_port="${BASH_REMATCH[2]}"
  fi
  local jump_key="$KEY_PATH"
  if [[ -f "$KEYS_DIR/$j_dest" ]]; then jump_key="$KEYS_DIR/$j_dest"; fi
  local cmd
  cmd="ssh -F $(printf '%q' "$SSH_CONFIG") -o ControlMaster=no -o ControlPath=none -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i $(printf '%q' "$jump_key")"
  if [[ -n "${KNOWN_HOSTS_FILE:-}" ]]; then
    cmd+=" -o UserKnownHostsFile=$(printf '%q' "$KNOWN_HOSTS_FILE")"
  fi
  [[ -n "$rest" ]] && cmd+=" -J $(printf '%q' "$rest")"
  [[ -n "$j_port" ]] && cmd+=" -p $(printf '%q' "$j_port")"
  cmd+=" -W '[%h]:%p' $(printf '%q' "$j_dest")"
  printf '%s' "$cmd"
}

# 强制非复用真实认证探测（杜绝 ControlMaster 掩盖密钥被删/配置改坏的假阳性）
probe_login() {
  local host="$1"
  local user="${2:-$DEFAULT_USER}"
  local port="${3:-$DEFAULT_PORT}"
  local timeout="${4:-10}"
  local jump="${5:-}"
  ensure_keypair

  local opts=(
    -n
    -F /dev/null
    -o ControlMaster=no
    -o ControlPath=none
    -o BatchMode=yes
    -o ConnectTimeout="$timeout"
    -o StrictHostKeyChecking=accept-new
    -o PasswordAuthentication=no
    -o KbdInteractiveAuthentication=no
    -o ChallengeResponseAuthentication=no
    -o PreferredAuthentications=publickey
    -o PubkeyAuthentication=yes
    -o IdentityAgent=/dev/null
    -o IdentitiesOnly=yes
    -i "$KEY_PATH"
    -p "$port"
  )
  if [[ -n "${KNOWN_HOSTS_FILE:-}" ]]; then
    opts+=( -o "UserKnownHostsFile=$KNOWN_HOSTS_FILE" )
  fi
  local pcmd="${PROBE_PROXY_CMD:-}"
  [[ -z "$pcmd" && -n "$jump" ]] && pcmd="$(proxy_cmd_for_jump "$jump")"
  if [[ -n "$pcmd" ]]; then
    opts+=( -o "ProxyCommand=$pcmd" )
  fi

  ssh "${opts[@]}" "${user}@${host}" "echo ok" >/dev/null 2>&1
}

# 设置 PROBE_PROXY_CMD 与 DIRECT_OPTS（lock/port 的远端改配置连接）
setup_conn_opts() {
  local alias="$1" jump="${2:-}"
  PROBE_PROXY_CMD="$(proxy_cmd_for_jump "$jump")"
  DIRECT_OPTS=( -F /dev/null -o ControlMaster=no -o ControlPath=none -o StrictHostKeyChecking=accept-new -o PasswordAuthentication=no -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i "$KEY_PATH" )
  if [[ -n "${KNOWN_HOSTS_FILE:-}" ]]; then
    DIRECT_OPTS+=( -o "UserKnownHostsFile=$KNOWN_HOSTS_FILE" )
  fi
  if [[ -n "$PROBE_PROXY_CMD" ]]; then
    DIRECT_OPTS+=( -o "ProxyCommand=$PROBE_PROXY_CMD" )
    echo "Note: $alias is reached via ProxyJump '$jump' (probes and remote changes go through it)."
  fi
}

# 远端 sshd 与看门狗公共函数库（注入 lock_cmd 与 port_cmd 的远程脚本）
remote_watchdog_lib() {
  cat <<'LIB'
if [ "$(id -u)" -eq 0 ]; then SUDO=""
elif command -v sudo >/dev/null 2>&1; then SUDO="sudo"
else echo "ERROR: not root and sudo not available" >&2; exit 1; fi

restart_sshd() {
  if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl restart ssh 2>/dev/null || $SUDO systemctl restart sshd
  else
    $SUDO service ssh restart 2>/dev/null || $SUDO service sshd restart
  fi
}

stop_watchdog_unit() {
  local u="$1"
  $SUDO rm -f "/run/${u}.armed"
  if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    $SUDO systemctl stop "${u}.timer" "${u}.service" 2>/dev/null || true
    $SUDO systemctl reset-failed "${u}.timer" "${u}.service" 2>/dev/null || true
  fi
  if [ -f "/run/${u}.pid" ]; then
    local wpid
    wpid=$(cat "/run/${u}.pid" 2>/dev/null || true)
    [ -n "$wpid" ] && $SUDO kill -TERM -- "-$wpid" "$wpid" 2>/dev/null || true
  fi
  $SUDO rm -f "/run/${u}.pid" "/run/${u}.sh"
}

arm_watchdog_unit() {
  local u="$1" sec="$2" body="$3"
  stop_watchdog_unit "$u"
  printf '%s\n' "$body" | $SUDO tee "/run/${u}.sh" >/dev/null
  $SUDO chmod 700 "/run/${u}.sh"
  $SUDO touch "/run/${u}.armed"
  if [ -d /run/systemd/system ] && command -v systemd-run >/dev/null 2>&1 \
     && $SUDO systemd-run --unit="$u" --on-active="$sec" /bin/sh "/run/${u}.sh" >/dev/null 2>&1; then
    echo "Watchdog armed via systemd-run (${u}.timer, ${sec}s)"
  else
    setsid /bin/sh -c "sleep $sec; [ -f /run/${u}.armed ] && /bin/sh /run/${u}.sh" </dev/null >/dev/null 2>&1 &
    echo $! | $SUDO tee "/run/${u}.pid" >/dev/null
    echo "Watchdog armed via background timer (${sec}s)"
  fi
}
LIB
}

# 解除远端回滚看门狗，并在远端确认 .armed 已不存在；失败自动重试 1 次，仍失败返回非零。
disarm_watchdog() {
  local unit="$1" target="$2" port="$3" extra="${4:-}"
  local attempt out
  for attempt in 1 2; do
    out=$(ssh "${DIRECT_OPTS[@]}" -p "$port" "$target" bash -s -- "$unit" "$extra" <<'REMOTE' 2>&1
UNIT="$1"; EXTRA="$2"
if [ "$(id -u)" -eq 0 ]; then SUDO=""; elif command -v sudo >/dev/null 2>&1; then SUDO="sudo"; else SUDO=""; fi
$SUDO rm -f "/run/${UNIT}.armed" 2>/dev/null || true
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  $SUDO systemctl stop "${UNIT}.timer" "${UNIT}.service" 2>/dev/null || true
  $SUDO systemctl reset-failed "${UNIT}.timer" "${UNIT}.service" 2>/dev/null || true
fi
if [ -f "/run/${UNIT}.pid" ]; then
  wpid=$(cat "/run/${UNIT}.pid" 2>/dev/null || true)
  [ -n "$wpid" ] && $SUDO kill -TERM -- "-$wpid" "$wpid" 2>/dev/null || true
fi
$SUDO rm -f "/run/${UNIT}.pid" "/run/${UNIT}.sh" 2>/dev/null || true
[ -n "$EXTRA" ] && $SUDO sh -c "rm -rf $EXTRA" 2>/dev/null || true
if [ -e "/run/${UNIT}.armed" ]; then
  echo "STILL_ARMED"
  exit 1
fi
echo "DISARMED"
REMOTE
    )
    if [[ "$out" == *DISARMED* ]]; then
      return 0
    fi
    sleep 1
  done
  echo "WARN: could not confirm watchdog '${unit}' was disarmed on $target:$port (output: ${out:-<none>})." >&2
  echo "      The remote change will be ROLLED BACK when the timer fires. To keep it, run on remote:" >&2
  echo "      rm -f /run/${unit}.armed; systemctl stop ${unit}.timer" >&2
  return 1
}

init_key_cmd() {
  if [[ -f "$KEY_PATH" ]]; then
    echo "Key already exists: $KEY_PATH (not overwriting)"
    ensure_keypair
    echo "Public key: $PUB_KEY_PATH"
    return 0
  fi
  mkdir -p "$(dirname "$KEY_PATH")"
  ssh-keygen -t ed25519 -f "$KEY_PATH" -N "" -C "ssh-vps" >/dev/null
  ensure_keypair
  echo "OK: generated ed25519 keypair"
  echo "  private: $KEY_PATH  (keep local, never share)"
  echo "  public : $PUB_KEY_PATH"
}

ensure_ssh_config_layout() {
  mkdir -p "$HOME/.ssh" "$HOME/.ssh/sockets" "$(dirname "$SSH_MAIN_CONFIG")" "$(dirname "$SSH_CONFIG")"
  chmod 700 "$HOME/.ssh" "$HOME/.ssh/sockets" 2>/dev/null || true
  [[ -f "$SSH_MAIN_CONFIG" ]] || touch "$SSH_MAIN_CONFIG"
  [[ -f "$SSH_CONFIG" ]] || touch "$SSH_CONFIG"
  chmod 600 "$SSH_MAIN_CONFIG" "$SSH_CONFIG" 2>/dev/null || true
}

# 统一 Python 配置引擎（负责 Include 注入、Host * 迁移、增删改查、保留自定义指令与模糊匹配）
cfg_py() {
  local py
  py="$(python_bin)" || { echo "ERROR: 需要可用的 python3（或 python）来读写 SSH 配置" >&2; return 127; }
  "$py" - "$@" <<'PY'
import re
import sys
from pathlib import Path

op = sys.argv[1]

def read_utf8(path):
    # 显式 UTF-8 + surrogateescape：Windows 上默认按 locale 解码会把中文注释读炸；
    # newline="" 保留原文件换行，不把 ~/.ssh/config 悄悄改成 CRLF
    with open(path, "r", encoding="utf-8", errors="surrogateescape", newline="") as f:
        return f.read()

def write_utf8(path, text):
    with open(path, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
        f.write(text)

def write_match(path, text, orig):
    # 原文件是 CRLF 就整体写回 CRLF，避免追加的别名块与原有行混用换行
    if "\r\n" in orig:
        text = re.sub(r"(?<!\r)\n", "\r\n", text)
    write_utf8(path, text)

MARKER_BEGIN = "# SSH_VPS_MANAGE BEGIN "
MARKER_END = "# SSH_VPS_MANAGE END "
CTRL_KEYS = {"controlmaster", "controlpath", "controlpersist"}
MANAGED_KEYS = {
    "host", "hostname", "user", "port", "identityfile", "identitiesonly",
    "identityagent", "usekeychain", "userknownhostsfile", "addkeystoagent",
    "controlmaster", "controlpath", "controlpersist", "serveraliveinterval",
}

def migrate_lines(lines, ctrl_path):
    out, i = [], 0
    while i < len(lines):
        line, s = lines[i], lines[i].strip()
        if s.lower().startswith("# global vps connection multiplexing"):
            i += 1
            continue
        if s.startswith(MARKER_BEGIN):
            j = i + 1
            while j < len(lines) and not lines[j].strip().startswith(MARKER_END):
                j += 1
            if j < len(lines):
                block = lines[i:j + 1]
                has_cm = any(
                    ln.strip() and not ln.strip().startswith("#")
                    and ln.strip().split(None, 1)[0].lower() == "controlmaster"
                    for ln in block
                )
                if not has_cm:
                    cm_lines = [
                        "  ControlMaster auto\n",
                        f"  ControlPath {ctrl_path}\n",
                        "  ControlPersist 10m\n",
                    ]
                    ins = next((k for k, b in enumerate(block) if b.strip().lower().startswith("serveraliveinterval")), len(block) - 1)
                    block = block[:ins] + cm_lines + block[ins:]
                out.extend(block)
                i = j + 1
                continue
        if re.match(r"^Host\s+\*\s*$", s, re.IGNORECASE):
            j = i + 1
            while j < len(lines) and not re.match(r"^(Host|Match)\s+", lines[j].strip(), re.IGNORECASE) and not lines[j].strip().startswith(MARKER_BEGIN):
                j += 1
            dirs = [b.strip().split(None, 1)[0].lower() for b in lines[i + 1:j] if b.strip() and not b.strip().startswith("#")]
            if dirs and all(d in CTRL_KEYS for d in dirs):
                i = j
                continue
        out.append(line)
        i += 1
    return out

def parse_blocks(p):
    if not p.exists():
        return []
    blocks, cur, in_block = [], None, False
    for line in read_utf8(p).splitlines():
        if line.startswith(MARKER_BEGIN):
            cur = {"alias": line[len(MARKER_BEGIN):].strip(), "host": "", "port": "22", "user": "root", "jump": "", "custom": []}
            in_block = True
        elif in_block and line.startswith(MARKER_END):
            blocks.append(cur)
            cur, in_block = None, False
        elif in_block:
            s = line.strip()
            if not s or s.startswith("#"):
                cur["custom"].append(line)
                continue
            parts = s.split(None, 1)
            k = parts[0].lower()
            v = parts[1].strip() if len(parts) > 1 else ""
            if k == "hostname":
                cur["host"] = v
            elif k == "port":
                cur["port"] = v
            elif k == "user":
                cur["user"] = v
            elif k == "proxyjump":
                cur["jump"] = v
                cur["custom"].append(f"  ProxyJump {v}")
            elif k not in MANAGED_KEYS:
                cur["custom"].append("  " + s)
    return blocks

if op == "ensure-include":
    main, inc = Path(sys.argv[2]), sys.argv[3]
    text = read_utf8(main) if main.exists() else ""
    target_ln = f"Include {inc}"
    if target_ln not in text:
        lines, out, ins = text.splitlines(keepends=True), [], False
        for ln in lines:
            out.append(ln)
            if not ins and ln.strip().startswith("Include "):
                out.append(target_ln + "\n")
                ins = True
        if not ins:
            out.insert(0, target_ln + "\n")
        write_match(main, "".join(out).rstrip("\n") + "\n", text)
        main.chmod(0o600)

elif op == "migrate":
    p, ctrl_path = Path(sys.argv[2]), sys.argv[3]
    if p.exists():
        orig = read_utf8(p)
        out = migrate_lines(orig.splitlines(keepends=True), ctrl_path)
        cleaned = re.sub(r"(?:\r?\n){3,}", "\n\n", "".join(out)).strip("\r\n")
        write_match(p, (cleaned + "\n") if cleaned else "", orig)
        p.chmod(0o600)

elif op in ("remove", "upsert"):
    p, alias = Path(sys.argv[2]), sys.argv[3]
    existing_custom = []
    if op == "upsert" and p.exists():
        for b in parse_blocks(p):
            if b["alias"] == alias:
                existing_custom = b["custom"]
                break
    orig = read_utf8(p) if p.exists() else ""
    lines = orig.splitlines(keepends=True)
    if op == "upsert":
        lines = migrate_lines(lines, sys.argv[8])
    out, i = [], 0
    while i < len(lines):
        s = lines[i].strip()
        if s == MARKER_BEGIN + alias:
            j = i + 1
            while j < len(lines) and lines[j].strip() != MARKER_END + alias:
                j += 1
            if j < len(lines):
                i = j + 1
                continue
        m = re.match(r"^Host\s+(.+)$", lines[i])
        if m and alias in m.group(1).split():
            i += 1
            while i < len(lines) and not re.match(r"^(Host|Match)\s+", lines[i]) and not lines[i].strip().startswith(MARKER_BEGIN):
                i += 1
            continue
        out.append(lines[i])
        i += 1
    text = re.sub(r"(?:\r?\n){3,}", "\n\n", "".join(out)).strip("\r\n")
    if op == "upsert":
        host, user, port, key_path, ctrl_path, is_mac, kh, jump = sys.argv[4:12]
        if jump:
            existing_custom = [c for c in existing_custom if not c.strip().lower().startswith("proxyjump ")]
            if jump.lower() not in ("none", "-"):
                existing_custom.append(f"  ProxyJump {jump}")
        blk = [
            f"{MARKER_BEGIN}{alias}",
            f"Host {alias}",
            f"  HostName {host}",
            f"  User {user}",
            f"  Port {port}",
            f"  IdentityFile {key_path}",
            "  IdentitiesOnly yes",
            "  IdentityAgent /dev/null",
        ]
        if is_mac == "1":
            blk.append("  UseKeychain yes")
        if kh:
            blk.append(f"  UserKnownHostsFile {kh}")
        blk.extend([
            "  AddKeysToAgent yes",
            "  ControlMaster auto",
            f"  ControlPath {ctrl_path}",
            "  ControlPersist 10m",
        ])
        blk.extend(existing_custom)
        blk.extend(["  ServerAliveInterval 30", f"{MARKER_END}{alias}"])
        block_text = "\n".join(blk)
        text = (text + "\n\n" + block_text) if text else block_text
    write_match(p, (text + "\n") if text else "", orig)
    p.chmod(0o600)

elif op == "list":
    for b in parse_blocks(Path(sys.argv[2])):
        print(f"{b['alias']:<18} {b['host']:<24} {b['user']:<10} {b['port']:<6}")

elif op == "records":
    for idx, b in enumerate(parse_blocks(Path(sys.argv[2])), 1):
        print(f"{idx:04d}|{b['alias']}|{b['host']}|{b['port']}|{b['user']}|{b['jump']}")

elif op == "resolve":
    target = sys.argv[3]
    hit = next((b for b in parse_blocks(Path(sys.argv[2])) if b["alias"] == target), None)
    print(f"{hit['host']}|{hit['port']}|{hit['user']}|{hit['jump']}" if hit else "|||")

elif op == "fuzzy":
    needle = sys.argv[3].strip().lower()
    aliases = [b["alias"] for b in parse_blocks(Path(sys.argv[2]))]
    if not aliases:
        print(needle); raise SystemExit(0)
    for fn in (lambda a: a.lower() == needle, lambda a: a.lower().startswith(needle), lambda a: needle in a.lower()):
        m = [a for a in aliases if fn(a)]
        if len(m) == 1:
            print(m[0]); raise SystemExit(0)
        if len(m) > 1:
            print("__AMBIGUOUS__:" + ",".join(m)); raise SystemExit(0)
    print(needle)
PY
}

ensure_include_in_main() {
  local include_target="~/.ssh/vps.config"
  [[ "$SSH_CONFIG" != "$HOME/.ssh/vps.config" ]] && include_target="$SSH_CONFIG"
  cfg_py ensure-include "$SSH_MAIN_CONFIG" "$include_target"
}

migrate_config_controlmaster() { cfg_py migrate "$SSH_CONFIG" "$CONTROL_PATH_PATTERN"; }
remove_alias_from_config()     { cfg_py remove "$SSH_CONFIG" "$1"; }
list_aliases()                 { cfg_py list "$SSH_CONFIG"; }
get_all_alias_records()        { cfg_py records "$SSH_CONFIG"; }
resolve_alias_host()           { cfg_py resolve "$SSH_CONFIG" "$1"; }
resolve_alias_fuzzy()          { cfg_py fuzzy "$SSH_CONFIG" "$1"; }

add_alias() {
  local alias="$1" host="$2" user="$3" port="$4" jump="${5:-}"
  local is_mac="0"
  [[ "$(uname -s)" == "Darwin" ]] && is_mac="1"
  ensure_include_in_main
  cfg_py upsert "$SSH_CONFIG" "$alias" "$host" "$user" "$port" "$KEY_PATH" "$CONTROL_PATH_PATTERN" "$is_mac" "${KNOWN_HOSTS_FILE:-}" "$jump"
}

migrate_cmd() {
  ensure_include_in_main
  migrate_config_controlmaster
  echo "OK: migrated ${SSH_CONFIG} (per-alias ControlMaster enforced; global Host * ControlMaster removed)"
}

sync_pubkey_to_host() {
  local host="$1" user="$2" port="$3" password="$4" jump="${5:-}"
  ensure_keypair

  if ! command -v expect >/dev/null 2>&1; then
    echo "ERROR: 'expect' is required for password-based key sync. Install: apt install -y expect" >&2
    return 1
  fi

  if [[ -z "$password" ]]; then
    echo "sync-key requires a password (--password-stdin / \$VPS_SSH_PASSWORD / --password)" >&2
    return 1
  fi

  local pub_raw pub_sq pcmd=""
  pub_raw="$(cat "$PUB_KEY_PATH")"
  pub_sq="'${pub_raw//\'/\'\\\'\'}'"
  [[ -n "$jump" ]] && pcmd="$(proxy_cmd_for_jump "$jump")"

  PASS="$password" \
  REMOTE_HOST="$host" \
  REMOTE_USER="$user" \
  REMOTE_PORT="$port" \
  PUB_SQ="$pub_sq" \
  KH_FILE="${KNOWN_HOSTS_FILE:-}" \
  PROXY_CMD="$pcmd" \
  expect <<'EXPECT'
set timeout 45
set pass $env(PASS)
set host $env(REMOTE_HOST)
set user $env(REMOTE_USER)
set port $env(REMOTE_PORT)
set kh $env(KH_FILE)
set pcmd $env(PROXY_CMD)

set extra_args {}
if {$kh ne ""} {
  lappend extra_args -o "UserKnownHostsFile=$kh"
}
if {$pcmd ne ""} {
  lappend extra_args -o "ProxyCommand=$pcmd"
}

set remote_cmd "PUB_LINE=$env(PUB_SQ); "
append remote_cmd {set -e; mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys; TMP=$(mktemp ~/.ssh/.vps_pub.XXXXXX); trap 'rm -f "$TMP"' EXIT; printf '%s\n' "$PUB_LINE" > "$TMP"; sort -u ~/.ssh/authorized_keys "$TMP" > ~/.ssh/authorized_keys.new && chmod 600 ~/.ssh/authorized_keys.new && mv ~/.ssh/authorized_keys.new ~/.ssh/authorized_keys && echo synced}

eval spawn ssh -tt -F /dev/null -o ControlMaster=no -o ControlPath=none -o StrictHostKeyChecking=accept-new -o PreferredAuthentications=password,keyboard-interactive -o PubkeyAuthentication=no -o IdentityAgent=/dev/null $extra_args -p $port "$user@$host" [list $remote_cmd]
expect {
  -re "(?i)password:" { send -- "$pass\r"; exp_continue }
  -re "synced" { exp_continue }
  eof {}
  timeout { exit 3 }
}
lassign [wait] pid spawnid os_flag ssh_exit
if {$ssh_exit != 0} {
  puts stderr "ERROR: ssh key-install failed (exit $ssh_exit)"
  exit 5
}
EXPECT
}

parse_target_port() {
  local target="$1"
  [[ "$target" == *"@"* ]] && target="${target#*@}"
  if [[ "$target" == "["* && "$target" == *"]"* ]]; then
    echo "${target}|"; return
  fi
  if [[ "$target" == *":"* && "$target" != *"["* && "$target" =~ ^([^:]+):([0-9]{1,5})$ ]]; then
    echo "${BASH_REMATCH[1]}|${BASH_REMATCH[2]}"; return
  fi
  echo "${target}|"
}

connect_target() {
  local input="$1"
  shift || true

  local user="$DEFAULT_USER" host_port="$input" has_user=0
  if [[ "$input" == *"@"* ]]; then
    has_user=1
    user="${input%@*}"
    host_port="${input#*@}"
  fi

  local parsed parsed_host parsed_port
  parsed=$(parse_target_port "$host_port")
  parsed_host="${parsed%%|*}"
  parsed_port="${parsed##*|}"

  local target="$input"
  local alias_hit="" rec=""
  if [[ "$has_user" -eq 0 ]]; then
    alias_hit=$(resolve_alias_fuzzy "$parsed_host")
    if [[ "$alias_hit" == __AMBIGUOUS__:* ]]; then
      echo "Ambiguous alias '$parsed_host': ${alias_hit#__AMBIGUOUS__:}" >&2
      echo "Tip: use a longer alias prefix." >&2
      return 2
    fi
    rec=$(resolve_alias_host "$alias_hit")
    if [[ -n "${rec//|/}" ]]; then
      target="$alias_hit"
      use_alias_key "$alias_hit"
    else
      target="${user}@${parsed_host}"
      ensure_keypair
    fi
  else
    if [[ -n "$parsed_port" ]]; then
      target="${user}@${parsed_host}"
    fi
    ensure_keypair
  fi

  local opts=( -F "$SSH_CONFIG" -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -o PreferredAuthentications=publickey -o PubkeyAuthentication=yes -i "$KEY_PATH" -o StrictHostKeyChecking=accept-new )
  [[ -n "${KNOWN_HOSTS_FILE:-}" ]] && opts+=( -o "UserKnownHostsFile=$KNOWN_HOSTS_FILE" )
  [[ -n "$parsed_port" ]] && opts+=( -p "$parsed_port" )
  [[ -t 0 && $# -gt 0 ]] && opts+=( -t )
  exec ssh "${opts[@]}" "$target" "$@"
}

add_cmd() {
  local alias="${1:-}" host="${2:-}"
  [[ -z "$alias" ]] && { echo "Usage: $SCRIPT_NAME add <alias> <host> [options]" >&2; exit 2; }
  [[ "$alias" =~ [^a-zA-Z0-9._-] ]] && { echo "ERROR: alias 只允许字母、数字、点、下划线、连字符" >&2; exit 2; }
  [[ -z "$host" ]] && { echo "ERROR: missing host argument" >&2; exit 2; }
  [[ "$host" =~ [[:space:]] ]] && { echo "ERROR: host 不能包含空白字符" >&2; exit 2; }
  [[ "$host" =~ [^a-zA-Z0-9.:_-] ]] && { echo "ERROR: host 含有不安全字符 (仅允许字母、数字、.:_-)" >&2; exit 2; }
  local user="$DEFAULT_USER" port="$DEFAULT_PORT" jump="" password="${VPS_SSH_PASSWORD:-}"

  shift 2
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user) shift; user="${1:-$DEFAULT_USER}" ;;
      --port) shift; port="${1:-$DEFAULT_PORT}"; [[ "$port" =~ ^[0-9]+$ ]] || { echo "ERROR: port 必须为数字" >&2; exit 2; }; [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { echo "ERROR: port 必须在 1-65535 范围内" >&2; exit 2; } ;;
      --jump) shift; jump="${1:-}" ;;
      --password) shift; password="${1:-}" ;;
      --password-stdin) IFS= read -r password || true ;;
      *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
    esac
    shift
  done

  local existing_rec
  existing_rec=$(resolve_alias_host "$alias")
  if [[ -n "${existing_rec//|/}" ]]; then
    use_alias_key "$alias"
  else
    new_alias_keypair "$alias" || { echo "ERROR: failed to generate per-host key for $alias" >&2; exit 1; }
  fi
  if ! add_alias "$alias" "$host" "$user" "$port" "$jump"; then
    echo "ERROR: failed to write alias '$alias' into $SSH_CONFIG (config not updated)" >&2
    exit 1
  fi
  local resolved _h _p _u eff_jump=""
  resolved=$(resolve_alias_host "$alias")
  IFS='|' read -r _h _p _u eff_jump <<< "$resolved"

  if [[ -n "$password" ]]; then
    if ! sync_pubkey_to_host "$host" "$user" "$port" "$password" "$eff_jump"; then
      echo "FAIL: alias '$alias' saved, but key sync failed — run '$SCRIPT_NAME sync-key $alias --password-stdin' to retry" >&2
      exit 1
    fi
    if ! probe_login "$host" "$user" "$port" 10 "$eff_jump"; then
      echo "FAIL: key synced to $user@$host:$port, but fresh publickey login probe failed" >&2
      exit 1
    fi
    echo "OK: key login verified (non-multiplexed probe)"
  fi
  echo "OK: added/updated alias '$alias' -> $user@$host:$port"
}

rm_cmd() {
  local alias="${1:-}"
  [[ -z "$alias" ]] && { usage; exit 2; }
  remove_alias_from_config "$alias"
  echo "OK: removed '$alias'"
}

sync_cmd() {
  local target="${1:-}" user="$DEFAULT_USER" port="$DEFAULT_PORT" jump="" password="${VPS_SSH_PASSWORD:-}"
  [[ -z "$target" ]] && { usage; exit 2; }
  shift

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --user) shift; user="${1:-$DEFAULT_USER}" ;;
      --port) shift; port="${1:-$DEFAULT_PORT}"; [[ "$port" =~ ^[0-9]+$ ]] || { echo "ERROR: port 必须为数字" >&2; exit 2; }; [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { echo "ERROR: port 必须在 1-65535 范围内" >&2; exit 2; } ;;
      --jump) shift; jump="${1:-}" ;;
      --password) shift; password="${1:-}" ;;
      --password-stdin) IFS= read -r password || true ;;
      *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
    esac
    shift
  done

  local alias_hit resolved
  alias_hit=$(resolve_alias_fuzzy "$target")
  if [[ "$alias_hit" == __AMBIGUOUS__:* ]]; then
    echo "Ambiguous alias '$target': ${alias_hit#__AMBIGUOUS__:}" >&2
    echo "Tip: use a longer alias prefix." >&2
    exit 2
  fi

  resolved=$(resolve_alias_host "$alias_hit")
  if [[ -n "${resolved//|/}" ]]; then
    local host_r port_r user_r jump_r
    IFS='|' read -r host_r port_r user_r jump_r <<< "$resolved"
    target="$host_r"
    [[ -n "$port_r" ]] && port="$port_r"
    [[ -n "$user_r" ]] && user="$user_r"
    [[ -z "$jump" && -n "$jump_r" ]] && jump="$jump_r"
    use_alias_key "$alias_hit"
  else
    ensure_keypair
  fi

  sync_pubkey_to_host "$target" "$user" "$port" "$password" "$jump" || exit $?
  if ! probe_login "$target" "$user" "$port" 10 "$jump"; then
    echo "FAIL: public key uploaded to $user@$target:$port, but fresh publickey login probe failed" >&2
    exit 1
  fi
  echo "OK: public key synced and verified on $user@$target:$port"
}

connect_cmd() {
  [[ $# -lt 1 ]] && { usage; exit 2; }
  connect_target "$1" "${@:2}"
}

list_cmd() {
  echo "Alias              Host                     User       Port"
  echo "---------------------------------------------------------"
  list_aliases
}

lock_cmd() {
  local target="${1:-}"
  [[ -z "$target" ]] && { echo "Usage: $SCRIPT_NAME lock <alias>" >&2; exit 2; }

  local alias_hit resolved host port user jump
  alias_hit=$(resolve_alias_fuzzy "$target")
  if [[ "$alias_hit" == __AMBIGUOUS__:* ]]; then
    echo "Ambiguous alias '$target': ${alias_hit#__AMBIGUOUS__:}" >&2; exit 2
  fi

  resolved=$(resolve_alias_host "$alias_hit")
  if [[ -z "${resolved//|/}" ]]; then
    echo "Alias '$target' not found" >&2; exit 1
  fi
  IFS='|' read -r host port user jump <<< "$resolved"
  port="${port:-22}"
  user="${user:-$DEFAULT_USER}"
  use_alias_key "$alias_hit"

  setup_conn_opts "$alias_hit" "$jump"

  echo "[1/3] Verifying fresh non-multiplexed key login to $alias_hit ($user@$host:$port)..."
  if ! probe_login "$host" "$user" "$port" 10 "$jump"; then
    echo "FAIL: key login probe failed. Cannot lock password before key works." >&2
    exit 1
  fi
  echo "OK: key login works."

  echo "[2/3] Arming ${ROLLBACK_TIMEOUT}s rollback watchdog and hardening sshd on remote..."
  if ! { remote_watchdog_lib; cat <<'REMOTE'; } | ssh "${DIRECT_OPTS[@]}" -p "$port" "$user@$host" bash -s -- "$ROLLBACK_TIMEOUT"
set -e
ROLLBACK_SEC="${1:-180}"
ERR_TMP=$(mktemp)
trap 'rm -f "$ERR_TMP"' EXIT

SSHD_CFG="/etc/ssh/sshd_config"
DROPIN_DIR="/etc/ssh/sshd_config.d"
TS=$(date +%Y%m%d%H%M%S)
BAK_CFG="$SSHD_CFG.ssh-vps.bak.$TS"
BAK_DROPIN="/etc/ssh/.ssh-vps-dropin.bak.$TS"
UNIT="sshvps-rollback"

$SUDO cp -p "$SSHD_CFG" "$BAK_CFG"
if [ -d "$DROPIN_DIR" ]; then
  $SUDO rm -rf "$BAK_DROPIN"
  $SUDO cp -a "$DROPIN_DIR" "$BAK_DROPIN"
fi

ROLLBACK_BODY="#!/bin/sh
[ -f \"/run/${UNIT}.armed\" ] || exit 0
rm -f \"/run/${UNIT}.armed\" \"/run/${UNIT}.pid\"
cp -p \"$BAK_CFG\" \"$SSHD_CFG\"
if [ -d \"$BAK_DROPIN\" ]; then
  rm -rf \"$DROPIN_DIR\"
  cp -a \"$BAK_DROPIN\" \"$DROPIN_DIR\"
  rm -rf \"$BAK_DROPIN\"
fi
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
else
  service ssh restart 2>/dev/null || service sshd restart 2>/dev/null || true
fi
rm -f \"/run/${UNIT}.sh\""

arm_watchdog_unit "$UNIT" "$ROLLBACK_SEC" "$ROLLBACK_BODY"

disarm_and_restore() {
  stop_watchdog_unit "$UNIT"
  $SUDO cp -p "$BAK_CFG" "$SSHD_CFG"
  $SUDO rm -f "$BAK_CFG"
  if [ -d "$BAK_DROPIN" ]; then
    $SUDO rm -rf "$DROPIN_DIR"
    $SUDO cp -a "$BAK_DROPIN" "$DROPIN_DIR"
    $SUDO rm -rf "$BAK_DROPIN"
  fi
}

# Match-block-safe directive setter using POSIX awk
set_directive() {
  local file="$1" key="$2" val="$3" tmpf
  tmpf=$(mktemp)
  awk -v k="$key" -v v="$val" '
    BEGIN { lk = tolower(k); in_match = 0; done_global = 0 }
    /^[[:space:]]*Match([[:space:]]|$)/ {
      if (!in_match && !done_global) { print k " " v; done_global = 1 }
      in_match = 1; print; next
    }
    {
      line = $0; sub(/^[[:space:]]*#?[[:space:]]*/, "", line)
      split(line, parts, /[[:space:]]+/); tok = tolower(parts[1])
      if (!in_match && tok == lk) {
        if (!done_global) { print k " " v; done_global = 1 }
        next
      }
      if (in_match && tok == lk && tolower(v) == "no" && $0 !~ /^[[:space:]]*#/) {
        print "  " k " no"; next
      }
      print
    }
    END { if (!done_global) print k " " v }
  ' "$file" > "$tmpf"
  $SUDO install -m 644 "$tmpf" "$file"
  rm -f "$tmpf"
}

if [ -d "$DROPIN_DIR" ]; then
  for f in "$DROPIN_DIR"/*.conf; do
    [ -f "$f" ] || continue
    for d in PasswordAuthentication KbdInteractiveAuthentication ChallengeResponseAuthentication; do
      if grep -qiE "^[[:space:]]*${d}[[:space:]]+yes" "$f"; then
        $SUDO sed -i -E "s/^[[:space:]]*(${d})[[:space:]]+yes([[:space:]].*)?$/\1 no/I" "$f"
        echo "Fixed override: $f ($d)"
      fi
    done
  done
fi

for d in PasswordAuthentication KbdInteractiveAuthentication ChallengeResponseAuthentication; do
  set_directive "$SSHD_CFG" "$d" "no"
done
set_directive "$SSHD_CFG" "PubkeyAuthentication" "yes"

if ! $SUDO sshd -t 2>"$ERR_TMP"; then
  echo "ERROR: sshd config test failed — restoring backup:" >&2
  cat "$ERR_TMP" >&2
  disarm_and_restore
  exit 1
fi

restart_sshd

EFF=$($SUDO sshd -T 2>/dev/null || true)
fail=0
for k in passwordauthentication kbdinteractiveauthentication; do
  v=$(printf '%s\n' "$EFF" | awk -v key="$k" 'tolower($1)==key{print $2; exit}')
  [ "$v" = "no" ] || { echo "WARNING: $k is '${v:-unknown}' (expected no)" >&2; fail=1; }
done
if [ "$fail" -ne 0 ]; then
  echo "ERROR: effective sshd config check failed — restoring immediately" >&2
  disarm_and_restore
  restart_sshd
  exit 1
fi
REMOTE
  then
    echo "FAIL: remote lock preparation/execution failed." >&2
    exit 1
  fi

  echo "[3/3] Re-verifying fresh login from local after sshd restart..."
  if ! probe_login "$host" "$user" "$port" 10 "$jump"; then
    echo "FAIL: post-restart login probe failed! Keeping remote watchdog active — sshd_config will auto-rollback within ${ROLLBACK_TIMEOUT}s." >&2
    exit 1
  fi

  if ! disarm_watchdog "sshvps-rollback" "$user@$host" "$port" "/etc/ssh/.ssh-vps-dropin.bak.* /etc/ssh/sshd_config.ssh-vps.bak.*"; then
    echo "FAIL: lock applied, but failed to disarm rollback watchdog on $alias_hit — changes will revert within ${ROLLBACK_TIMEOUT}s." >&2
    exit 1
  fi

  echo "Done: password & keyboard-interactive auth disabled and fresh key login verified (watchdog disarmed)."
}

port_cmd() {
  local target="${1:-}" newport="${2:-}"
  if [[ -z "$target" ]]; then
    echo "Usage: $SCRIPT_NAME port <alias> [newport]   (省略 newport 则随机高端口 20000-29999)" >&2
    exit 2
  fi

  local alias_hit resolved host port user jump
  alias_hit=$(resolve_alias_fuzzy "$target")
  if [[ "$alias_hit" == __AMBIGUOUS__:* ]]; then
    echo "Ambiguous alias '$target': ${alias_hit#__AMBIGUOUS__:}" >&2; exit 2
  fi
  resolved=$(resolve_alias_host "$alias_hit")
  if [[ -z "${resolved//|/}" ]]; then
    echo "Alias '$target' not found" >&2; exit 1
  fi
  IFS='|' read -r host port user jump <<< "$resolved"
  port="${port:-22}"
  user="${user:-$DEFAULT_USER}"

  if [[ -z "$newport" && -n "${VPS_HARDEN_PORT:-}" ]]; then
    newport="$VPS_HARDEN_PORT"
  fi
  if [[ -z "$newport" ]]; then
    newport="$(random_high_port)"
    while [[ "$newport" == "$port" ]]; do newport="$(random_high_port)"; done
  fi
  if ! [[ "$newport" =~ ^[0-9]+$ ]] || [ "$newport" -lt 1 ] || [ "$newport" -gt 65535 ]; then
    echo "ERROR: newport 必须是 1-65535 的数字" >&2; exit 2
  fi

  if [[ "$port" == "$newport" ]]; then
    echo "Alias '$alias_hit' already on port $newport — nothing to do."; exit 0
  fi

  use_alias_key "$alias_hit"
  setup_conn_opts "$alias_hit" "$jump"

  echo "Changing SSH port for $alias_hit ($user@$host): $port -> $newport"

  echo "[1/5] Verifying fresh key login on current port $port..."
  if ! probe_login "$host" "$user" "$port" 10 "$jump"; then
    echo "FAIL: key login on port $port failed. Fix key login first (sync-key)." >&2; exit 1
  fi

  echo "[1b/5] Preflight checking native nftables input chains for new port $newport..."
  if ! { remote_watchdog_lib; cat <<'REMOTE'; } | ssh "${DIRECT_OPTS[@]}" -p "$port" "$user@$host" bash -s -- "$newport"
NEW_PORT="$1"
if command -v nft >/dev/null 2>&1; then
  BLOCKERS=""
  while IFS= read -r t; do
    [ -z "$t" ] && continue
    # UFW / iptables-nft tables are managed by UFW or iptables; check only other native nft tables.
    case "$t" in
      "table ip filter"|"table ip6 filter"|"table ip nat"|"table ip6 nat"|"table ip mangle"|"table ip6 mangle"|"table ip raw"|"table ip6 raw"|"table ip security"|"table ip6 security") continue ;;
    esac
    spec=${t#table }
    rules=$($SUDO nft list table $spec 2>/dev/null || true)
    if printf '%s\n' "$rules" | grep -qE 'hook[[:space:]]+input.*policy[[:space:]]+drop'; then
      if ! printf '%s\n' "$rules" | grep -qE "dport[[:space:]]+${NEW_PORT}([^0-9]|$)"; then
        BLOCKERS="${BLOCKERS}${BLOCKERS:+
}  $t"
      fi
    fi
  done <<EOF
$($SUDO nft list tables 2>/dev/null || true)
EOF
  if [ -n "$BLOCKERS" ]; then
    echo "ERROR: native nftables input chain with policy drop does not allow new port $NEW_PORT:" >&2
    printf '%s\n' "$BLOCKERS" >&2
    echo "Hint: add an accept rule for tcp dport $NEW_PORT to the nftables config and reload, or unify the firewall to UFW (references/ufw-firewall.md)." >&2
    exit 3
  fi
fi
echo "firewall-preflight-ok"
REMOTE
  then
    echo "FAIL: firewall preflight failed — not changing sshd. Resolve the native nftables rule first (see above)." >&2
    exit 1
  fi

  echo "[2/5] Arming ${ROLLBACK_TIMEOUT}s watchdog & adding port $newport alongside $port..."
  if ! { remote_watchdog_lib; cat <<'REMOTE'; } | ssh "${DIRECT_OPTS[@]}" -p "$port" "$user@$host" bash -s -- "$port" "$newport" "$ROLLBACK_TIMEOUT"
set -e
OLD_PORT="$1"; NEW_PORT="$2"; ROLLBACK_SEC="${3:-180}"
ERR_TMP=$(mktemp); CFG_TMP=$(mktemp)
trap 'rm -f "$ERR_TMP" "$CFG_TMP"' EXIT

SSHD_CFG="/etc/ssh/sshd_config"
DROPIN_DIR="/etc/ssh/sshd_config.d"
DROPIN_FILE="$DROPIN_DIR/00-ssh-vps-port.conf"
TS=$(date +%Y%m%d%H%M%S)
BAK_CFG="$SSHD_CFG.ssh-vps-port.bak.$TS"
BAK_PORT_DROPIN="/etc/ssh/.ssh-vps-port-dropin.bak.$TS"
HAD_PORT_DROPIN=0
UNIT="sshvps-port-rollback"

$SUDO cp -p "$SSHD_CFG" "$BAK_CFG"
if [ -f "$DROPIN_FILE" ]; then
  $SUDO cp -p "$DROPIN_FILE" "$BAK_PORT_DROPIN"
  HAD_PORT_DROPIN=1
fi

ROLLBACK_BODY="#!/bin/sh
[ -f \"/run/${UNIT}.armed\" ] || exit 0
rm -f \"/run/${UNIT}.armed\" \"/run/${UNIT}.pid\"
cp -p \"$BAK_CFG\" \"$SSHD_CFG\"
if [ \"$HAD_PORT_DROPIN\" = \"1\" ] && [ -f \"$BAK_PORT_DROPIN\" ]; then
  mv -f \"$BAK_PORT_DROPIN\" \"$DROPIN_FILE\"
else
  rm -f \"$DROPIN_FILE\" \"$BAK_PORT_DROPIN\"
fi
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
else
  service ssh restart 2>/dev/null || service sshd restart 2>/dev/null || true
fi
if command -v ufw >/dev/null 2>&1; then
  ufw delete allow \"$NEW_PORT/tcp\" >/dev/null 2>&1 || true
  ufw allow \"$OLD_PORT/tcp\" >/dev/null 2>&1 || true
fi
if command -v firewall-cmd >/dev/null 2>&1; then
  firewall-cmd --permanent --remove-port=\"$NEW_PORT/tcp\" >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-port=\"$OLD_PORT/tcp\" >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
fi
rm -f \"/run/${UNIT}.sh\""

arm_watchdog_unit "$UNIT" "$ROLLBACK_SEC" "$ROLLBACK_BODY"

$SUDO mkdir -p "$DROPIN_DIR"
if ! grep -qE "^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d" "$SSHD_CFG"; then
  { echo "Include /etc/ssh/sshd_config.d/*.conf"; cat "$SSHD_CFG"; } > "$CFG_TMP"
  $SUDO install -m 644 "$CFG_TMP" "$SSHD_CFG"
fi
$SUDO sed -i -E "s/^([[:space:]]*Port[[:space:]]+.*)$/# ssh-vps disabled: \1/I" "$SSHD_CFG"
printf '# Managed by ssh-vps (port change)\nPort %s\nPort %s\n' "$OLD_PORT" "$NEW_PORT" | $SUDO tee "$DROPIN_FILE" >/dev/null

if command -v ufw >/dev/null 2>&1; then $SUDO ufw allow "$NEW_PORT/tcp" >/dev/null 2>&1 || true; fi
if command -v firewall-cmd >/dev/null 2>&1; then $SUDO firewall-cmd --permanent --add-port="$NEW_PORT/tcp" >/dev/null 2>&1 || true; $SUDO firewall-cmd --reload >/dev/null 2>&1 || true; fi
command -v nft >/dev/null 2>&1 && echo "NOTE: nftables present — preflight passed (no blocking native input drop chain found)."

if ! $SUDO sshd -t 2>"$ERR_TMP"; then
  echo "ERROR: sshd config test failed — restoring:" >&2; cat "$ERR_TMP" >&2
  /bin/sh "/run/${UNIT}.sh"
  stop_watchdog_unit "$UNIT"
  exit 1
fi

restart_sshd
echo "added"
REMOTE
  then
    echo "FAIL: could not add new port on remote (config test failed / restored)." >&2; exit 1
  fi

  echo "[3/5] Testing fresh non-multiplexed connection on new port $newport..."
  if ! probe_login "$host" "$user" "$newport" 10 "$jump"; then
    echo "FAIL: cannot reach $host on new port $newport." >&2
    echo "      Most likely provider security-group/firewall, native nftables rules, or Ubuntu ssh.socket blocks $newport. Rolling back..." >&2
    { remote_watchdog_lib; cat <<'REMOTE'; } | ssh "${DIRECT_OPTS[@]}" -p "$port" "$user@$host" bash -s -- "$newport" "$port" || true
NEW_PORT="$1"; OLD_PORT="${2:-}"
UNIT="sshvps-port-rollback"
if [ -f "/run/${UNIT}.sh" ]; then
  $SUDO /bin/sh "/run/${UNIT}.sh"
else
  SSHD_CFG="/etc/ssh/sshd_config"; DROPIN_DIR="/etc/ssh/sshd_config.d"
  last=$(ls -1t "$SSHD_CFG".ssh-vps-port.bak.* 2>/dev/null | head -1)
  [ -n "$last" ] && $SUDO cp -p "$last" "$SSHD_CFG"
  $SUDO rm -f "$DROPIN_DIR/00-ssh-vps-port.conf"
  $SUDO sshd -t 2>/dev/null && restart_sshd || true
fi
if command -v ufw >/dev/null 2>&1; then
  $SUDO ufw delete allow "$NEW_PORT/tcp" >/dev/null 2>&1 || true
  [ -n "$OLD_PORT" ] && $SUDO ufw allow "$OLD_PORT/tcp" >/dev/null 2>&1 || true
fi
if command -v firewall-cmd >/dev/null 2>&1; then
  $SUDO firewall-cmd --permanent --remove-port="$NEW_PORT/tcp" >/dev/null 2>&1 || true
  [ -n "$OLD_PORT" ] && $SUDO firewall-cmd --permanent --add-port="$OLD_PORT/tcp" >/dev/null 2>&1 || true
  $SUDO firewall-cmd --reload >/dev/null 2>&1 || true
fi
stop_watchdog_unit "$UNIT"
$SUDO rm -f /etc/ssh/sshd_config.ssh-vps-port.bak.* /etc/ssh/.ssh-vps-port-dropin.bak.* 2>/dev/null || true
echo "rolled back"
REMOTE
    echo "Rolled back. Old port $port is still active; nothing changed." >&2
    exit 1
  fi

  echo "[4/5] New port verified. Removing old port $port..."
  if ! { remote_watchdog_lib; cat <<'REMOTE'; } | ssh "${DIRECT_OPTS[@]}" -p "$newport" "$user@$host" bash -s -- "$port" "$newport"
set -e
OLD_PORT="$1"; NEW_PORT="$2"
ERR_TMP=$(mktemp)
trap 'rm -f "$ERR_TMP"' EXIT
DROPIN_DIR="/etc/ssh/sshd_config.d"
printf '# Managed by ssh-vps (port change)\nPort %s\n' "$NEW_PORT" | $SUDO tee "$DROPIN_DIR/00-ssh-vps-port.conf" >/dev/null
if ! $SUDO sshd -t 2>"$ERR_TMP"; then
  echo "ERROR: sshd config test failed on finalize:" >&2; cat "$ERR_TMP" >&2; exit 1
fi
restart_sshd
if command -v ufw >/dev/null 2>&1; then
  $SUDO ufw delete allow "$OLD_PORT/tcp" >/dev/null 2>&1 || true
fi
if command -v firewall-cmd >/dev/null 2>&1; then
  $SUDO firewall-cmd --permanent --remove-port="$OLD_PORT/tcp" >/dev/null 2>&1 || true
  $SUDO firewall-cmd --reload >/dev/null 2>&1 || true
fi
echo "finalized"
REMOTE
  then
    echo "FAIL: finalize failed; remote watchdog (${ROLLBACK_TIMEOUT}s) remains armed to restore port $port." >&2
    exit 1
  fi

  echo "[5/5] Verifying new port still works after finalize..."
  if probe_login "$host" "$user" "$newport" 10 "$jump"; then
    if ! disarm_watchdog "sshvps-port-rollback" "$user@$host" "$newport" "/etc/ssh/.ssh-vps-port-dropin.bak.* /etc/ssh/sshd_config.ssh-vps-port.bak.*"; then
      echo "FAIL: new port $newport responds, but failed to disarm rollback watchdog — remote will revert to port $port within ${ROLLBACK_TIMEOUT}s. Local alias NOT updated." >&2
      exit 1
    fi
    if ! add_alias "$alias_hit" "$host" "$user" "$newport"; then
      echo "FAIL: new port $newport works but writing alias '$alias_hit' failed; update vps.config manually (Port $newport)." >&2
      exit 1
    fi
    echo "OK: $alias_hit is now on port $newport (alias updated, watchdog disarmed). Old port $port closed."
    echo "Connect with: $SCRIPT_NAME $alias_hit"
  else
    echo "FAIL: new port stopped responding after finalize! Remote watchdog will auto-rollback to port $port within ${ROLLBACK_TIMEOUT}s." >&2
    exit 1
  fi
}

status_cmd() {
  local target="${1:-}"

  if [[ "$target" == "--all" || -z "$target" ]]; then
    local records
    records=$(get_all_alias_records)
    if [[ -z "$records" ]]; then
      echo "No managed aliases found." >&2
      exit 0
    fi
    printf "%-18s %-24s %s\n" "Alias" "Host" "Status"
    echo "---------------------------------------------------------"
    export SSH_CONFIG KEY_PATH PUB_KEY_PATH LEGACY_KEY_PATH KEYS_DIR VPS_PUBLIC_KEY_PATH KNOWN_HOSTS_FILE DEFAULT_USER DEFAULT_PORT
    export -f ensure_keypair proxy_cmd_for_jump probe_login
    printf '%s\n' "$records" | xargs -P 8 -I {} bash -c '
      IFS="|" read -r idx a h p u j <<< "$1"
      if [[ -f "$KEYS_DIR/$a" ]]; then
        KEY_PATH="$KEYS_DIR/$a"; PUB_KEY_PATH="${KEY_PATH}.pub"
      else
        KEY_PATH="$LEGACY_KEY_PATH"; PUB_KEY_PATH="${VPS_PUBLIC_KEY_PATH:-${KEY_PATH}.pub}"
      fi
      if [[ ! -f "$KEY_PATH" ]]; then
        printf "%s|%-18s %-24s \033[33mno-key\033[0m\n" "$idx" "$a" "$h"
        exit 0
      fi
      if probe_login "$h" "${u:-$DEFAULT_USER}" "${p:-22}" 5 "$j"; then
        printf "%s|%-18s %-24s \033[32monline\033[0m\n" "$idx" "$a" "$h"
      else
        printf "%s|%-18s %-24s \033[31moffline\033[0m\n" "$idx" "$a" "$h"
      fi
    ' _ "{}" | sort -t'|' -k1,1n | cut -d'|' -f2-
  else
    local alias_hit resolved host port user jump
    alias_hit=$(resolve_alias_fuzzy "$target")
    if [[ "$alias_hit" == __AMBIGUOUS__:* ]]; then
      echo "Ambiguous alias '$target': ${alias_hit#__AMBIGUOUS__:}" >&2
      exit 2
    fi
    resolved=$(resolve_alias_host "$alias_hit")
    if [[ -z "${resolved//|/}" ]]; then
      echo "Alias '$target' not found" >&2
      exit 1
    fi
    IFS='|' read -r host port user jump <<< "$resolved"
    use_alias_key "$alias_hit"
    if probe_login "$host" "${user:-$DEFAULT_USER}" "${port:-22}" 5 "$jump"; then
      echo "$alias_hit ($host): online"
      return 0
    else
      echo "$alias_hit ($host): offline"
      return 1
    fi
  fi
}

info_cmd() {
  local target="${1:-}"
  [[ -z "$target" ]] && { echo "Usage: $SCRIPT_NAME info <alias>" >&2; exit 2; }

  local alias_hit resolved host port user jump
  alias_hit=$(resolve_alias_fuzzy "$target")
  if [[ "$alias_hit" == __AMBIGUOUS__:* ]]; then
    echo "Ambiguous alias '$target': ${alias_hit#__AMBIGUOUS__:}" >&2
    exit 2
  fi
  resolved=$(resolve_alias_host "$alias_hit")
  if [[ -z "${resolved//|/}" ]]; then
    echo "Alias '$target' not found" >&2
    exit 1
  fi
  IFS='|' read -r host port user jump <<< "$resolved"
  port="${port:-22}"
  user="${user:-$DEFAULT_USER}"
  use_alias_key "$alias_hit"

  local opts=( -F "$SSH_CONFIG" -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i "$KEY_PATH" )
  [[ -n "${KNOWN_HOSTS_FILE:-}" ]] && opts+=( -o "UserKnownHostsFile=$KNOWN_HOSTS_FILE" )

  echo "=== $alias_hit ($user@$host:$port) ==="
  ssh "${opts[@]}" "$alias_hit" bash -s <<'REMOTE'
echo "Hostname : $(hostname)"
echo "OS       : $(cat /etc/os-release 2>/dev/null | grep ^PRETTY_NAME | cut -d= -f2 | tr -d '"' || uname -s)"
echo "Kernel   : $(uname -r)"
echo "CPU      : $(grep -c ^processor /proc/cpuinfo 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null) cores"
echo "Memory   : $(free -h 2>/dev/null | awk '/^Mem:/{print $2 " total, " $3 " used"}' || echo 'N/A')"
echo "Disk     : $(df -h / | awk 'NR==2{print $2 " total, " $3 " used, " $5 " usage"}')"
echo "IP       : $(hostname -I 2>/dev/null | awk '{print $1}' || ip addr show 2>/dev/null | grep 'inet ' | grep -v 127.0.0.1 | awk '{print $2}' | head -1)"
echo "Uptime   : $(uptime -p 2>/dev/null || uptime | sed 's/.*up /up /' | sed 's/,.*load.*//')"
REMOTE
}

pull_cmd() {
  local target="${1:-}" remote_path="${2:-}" local_path="${3:-}"
  if [[ -z "$target" || -z "$remote_path" ]]; then
    echo "Usage: $SCRIPT_NAME pull <alias> <remote_path> [local_path]" >&2
    exit 2
  fi

  local alias_hit resolved
  alias_hit=$(resolve_alias_fuzzy "$target")
  if [[ "$alias_hit" == __AMBIGUOUS__:* ]]; then
    echo "Ambiguous alias '$target': ${alias_hit#__AMBIGUOUS__:}" >&2; exit 2
  fi
  resolved=$(resolve_alias_host "$alias_hit")
  if [[ -z "${resolved//|/}" ]]; then
    echo "Alias '$target' not found" >&2; exit 1
  fi

  local filename
  filename="$(basename "$remote_path")"
  [[ -z "$local_path" ]] && local_path="${TMPDIR:-/tmp}/hermes-vps-patch/${alias_hit}/${filename}"

  use_alias_key "$alias_hit"
  local scp_opts=( -F "$SSH_CONFIG" -o StrictHostKeyChecking=accept-new -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i "$KEY_PATH" )
  [[ -n "${KNOWN_HOSTS_FILE:-}" ]] && scp_opts+=( -o "UserKnownHostsFile=$KNOWN_HOSTS_FILE" )

  mkdir -p "$(dirname "$local_path")"
  if scp "${scp_opts[@]}" "$alias_hit:$remote_path" "$local_path"; then
    echo "OK: pulled $alias_hit:$remote_path -> $local_path"
    if [[ ! -f "${local_path}.bak" ]]; then
      cp -p "$local_path" "${local_path}.bak"
      echo "    backup created: ${local_path}.bak"
    else
      echo "    backup preserved: ${local_path}.bak (existing baseline kept)"
    fi
  else
    echo "ERROR: failed to pull $alias_hit:$remote_path" >&2
    exit 1
  fi
}

push_cmd() {
  local target="${1:-}" local_path="${2:-}" remote_path="${3:-}" check_cmd=""
  if [[ -z "$target" || -z "$local_path" || -z "$remote_path" ]]; then
    echo "Usage: $SCRIPT_NAME push <alias> <local_path> <remote_path> [--check '<command>']" >&2
    exit 2
  fi

  shift 3 || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --check) shift; check_cmd="${1:-}" ;;
      *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
  done

  if [[ ! -f "$local_path" ]]; then
    echo "ERROR: local file not found: $local_path" >&2; exit 1
  fi

  local alias_hit resolved
  alias_hit=$(resolve_alias_fuzzy "$target")
  if [[ "$alias_hit" == __AMBIGUOUS__:* ]]; then
    echo "Ambiguous alias '$target': ${alias_hit#__AMBIGUOUS__:}" >&2; exit 2
  fi
  resolved=$(resolve_alias_host "$alias_hit")
  if [[ -z "${resolved//|/}" ]]; then
    echo "Alias '$target' not found" >&2; exit 1
  fi

  use_alias_key "$alias_hit"
  local common_opts=( -F "$SSH_CONFIG" -o StrictHostKeyChecking=accept-new -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i "$KEY_PATH" )
  [[ -n "${KNOWN_HOSTS_FILE:-}" ]] && common_opts+=( -o "UserKnownHostsFile=$KNOWN_HOSTS_FILE" )

  local ts remote_bak backup_state q_rpath q_rbak
  ts="$(date +%Y%m%d%H%M%S)-$$"
  remote_bak="${remote_path}.bak.${ts}"
  printf -v q_rpath '%q' "$remote_path"
  printf -v q_rbak '%q' "$remote_bak"

  if ! backup_state=$(ssh "${common_opts[@]}" "$alias_hit" "bash -s -- $q_rpath $q_rbak" <<'REMOTE'
set -e
RPATH="$1"; RBAK="$2"
mkdir -p "$(dirname "$RPATH")"
if [ -f "$RPATH" ]; then
  cp -p "$RPATH" "$RBAK"
  echo "EXISTED"
else
  echo "NEW"
fi
REMOTE
  ); then
    echo "ERROR: failed to prepare remote backup for $alias_hit:$remote_path" >&2
    exit 1
  fi

  if ! scp "${common_opts[@]}" "$local_path" "$alias_hit:$remote_path"; then
    echo "ERROR: failed to push $local_path to $alias_hit:$remote_path" >&2
    if [[ "$backup_state" == "EXISTED" ]]; then
      ssh "${common_opts[@]}" "$alias_hit" "bash -s -- $q_rpath $q_rbak" <<'REMOTE' >/dev/null 2>&1 || true
[ -f "$2" ] && mv -f "$2" "$1"
REMOTE
    fi
    exit 1
  fi

  echo "OK: pushed $local_path -> $alias_hit:$remote_path"
  [[ "$backup_state" == "EXISTED" ]] && echo "    remote backup: $remote_bak"

  if [[ -n "$check_cmd" ]]; then
    echo "Running remote verification: $check_cmd"
    if ssh "${common_opts[@]}" "$alias_hit" "$check_cmd"; then
      echo "OK: verification passed"
    else
      echo "FAIL: remote verification failed for: $check_cmd — rolling back automatically..." >&2
      if ssh "${common_opts[@]}" "$alias_hit" "bash -s -- $q_rpath $q_rbak $backup_state" <<'REMOTE'
set -e
RPATH="$1"; RBAK="$2"; STATE="$3"
if [ "$STATE" = "EXISTED" ] && [ -f "$RBAK" ]; then
  mv -f "$RBAK" "$RPATH"
else
  rm -f "$RPATH"
fi
REMOTE
      then
        if [[ "$backup_state" == "EXISTED" ]]; then
          echo "ROLLED BACK: restored $alias_hit:$remote_path from $remote_bak" >&2
        else
          echo "ROLLED BACK: removed invalid new file $alias_hit:$remote_path" >&2
        fi
      else
        echo "ERROR: automatic rollback failed! Manual backup on remote: $remote_bak" >&2
      fi
      exit 1
    fi
  fi
}

main() {
  local cmd="${1:-help}"
  if [[ "$cmd" == "help" || "$cmd" == "--help" || "$cmd" == "-h" ]]; then
    usage; return 0
  fi
  if [[ "$cmd" == "init-key" || "$cmd" == "initkey" || "$cmd" == "keygen" ]]; then
    shift; init_key_cmd "$@"; return $?
  fi
  if ! python_bin >/dev/null; then
    echo "ERROR: 需要可用的 python3（或 python）；Windows 上请安装真实 Python（应用商店占位 stub 不算）。Debian/Ubuntu: apt install -y python3" >&2
    exit 127
  fi

  ensure_ssh_config_layout
  case "$cmd" in
    add)            shift; add_cmd "$@" ;;
    rm|remove|del)  shift; rm_cmd "$@" ;;
    migrate)        shift; migrate_cmd "$@" ;;
    sync-key)       shift; sync_cmd "$@" ;;
    list)           list_cmd ;;
    lock)           shift; lock_cmd "$@" ;;
    port)           shift; port_cmd "$@" ;;
    status)         shift; status_cmd "$@" ;;
    info)           shift; info_cmd "$@" ;;
    pull|fetch|get) shift; pull_cmd "$@" ;;
    push|put)       shift; push_cmd "$@" ;;
    connect)        shift; connect_cmd "$@" ;;
    *)              connect_cmd "$@" ;;
  esac
}

if [[ "${SSH_VPS_NO_MAIN:-0}" != "1" ]]; then
  main "$@"
fi
