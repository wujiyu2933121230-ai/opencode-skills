#!/usr/bin/env bash
# 客户端私钥体检：字节基线、行宽、末尾换行、编码、可读性、指纹
# 用法: bash keyfile-doctor.sh <私钥路径>
set -u
key="${1:-}"
if [ -z "$key" ] || [ ! -f "$key" ]; then
  echo "usage: bash keyfile-doctor.sh <private-key-path>" >&2
  exit 2
fi

size=$(wc -c < "$key" | tr -d ' ')
lines=$(wc -l < "$key" | tr -d ' ')
widths=$(awk '{printf "%s ", length}' "$key")
first=$(head -1 "$key")

echo "file       : $key"
echo "bytes      : $size"
echo "nl_count   : $lines"
echo "line_width : $widths"
echo "first_line : $first"

if tail -c1 "$key" | od -An -c | grep -q '\\n'; then
  echo "trailing_nl: yes"
else
  echo "trailing_nl: NO  <-- 少末尾换行会让 OpenSSH 报 error in libcrypto / invalid format"
fi

if head -c2 "$key" | od -An -tx1 | grep -qi 'ff fe\|fe ff'; then
  echo "encoding   : UTF-16  <-- 必须转 UTF-8"
fi
if grep -q $'\r' "$key" 2>/dev/null; then
  echo "crlf       : YES  <-- 必须转 LF"
fi

chmod 600 "$key" 2>/dev/null
out=$(ssh-keygen -y -f "$key" 2>&1)
rc=$?
if [ $rc -eq 0 ]; then
  echo "load       : OK"
  echo "publickey  : ${out:0:48}..."
  echo "fingerprint: $(printf '%s\n' "$out" | ssh-keygen -lf - | awk '{print $2}')"
  echo
  echo "下一步：在服务端对已授权公钥清单跑 ssh-keygen -lf <清单路径>，两边指纹应相同"
else
  echo "load       : FAILED"
  echo "error      : $(printf '%s' "$out" | tail -1)"
  echo
  echo "ed25519 字节基线: 无comment 387B / comment 9字符 399B / comment 21字符 411B"
  echo "行宽应为       : 35 70 70 70 70 <44或更少> 33"
  exit 1
fi
