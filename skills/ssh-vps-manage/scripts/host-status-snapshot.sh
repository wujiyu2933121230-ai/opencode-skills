#!/usr/bin/env bash
# host-status-snapshot.sh — 单机状态快照（只读，无副作用）
# 用法（远端执行，可从本机灌入）：
#   ssh -F ~/.ssh/vps.config -i ~/.ssh/vps -o ControlMaster=no -o ControlPath=none <alias> \
#     'bash -s -- <域名1> <域名2>' < ~/.hermes/skills/ssh-vps-manage/scripts/host-status-snapshot.sh
#   在目标机上：bash host-status-snapshot.sh [要核证书的域名 ...]
# 采集内容：身份/CPU/负载内存磁盘/失败单元/关键单元/容器/监听端口/高内存进程/fail2ban/TLS 到期。
# 不采集对外可达性——那必须从另一台机器测（见 references/host-health-check.md）。
# 只做读取，不含任何会改变状态的动词，可直接在生产机上跑。
set -u

hr() { printf '\n=== %s ===\n' "$1"; }

hr identity
hostnamectl 2>/dev/null | sed -n '1,8p'
printf 'time : %s (%s)\n' "$(date '+%F %T %Z')" "$(timedatectl show -p Timezone --value 2>/dev/null)"
printf 'virt : %s\n' "$(systemd-detect-virt 2>/dev/null || echo none)"

hr cpu
lscpu | grep -E '^(Architecture|Vendor ID|Model name|CPU\(s\)|Thread\(s\) per core|Core\(s\) per socket|Socket\(s\)|L2 cache|L3 cache|Virtualization|Hypervisor vendor)' || true
echo 'note: 虚拟机上 Model name 与 socket 计数是 QEMU 上报的呈现，不等于宿主真实 CPU/物理路数'

hr 'load / memory / disk'
uptime
free -h
df -h / | tail -1

hr 'failed units'
systemctl --failed --no-legend --no-pager 2>/dev/null || true

hr 'key units'
for u in ssh sshd docker containerd caddy nginx 自建 agent 监控 agent fail2ban chrony cron; do
  s=$(systemctl show -p ActiveState --value "$u" 2>/dev/null)
  e=$(systemctl show -p UnitFileState --value "$u" 2>/dev/null)
  [ -n "$s" ] && printf '%-16s active=%-10s unit=%-8s\n' "$u" "$s" "${e:-?}"
done

hr containers
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  docker ps -a --format '{{.Names}}\t{{.Status}}\t{{.Ports}}' | head -40
  for c in $(docker ps -q 2>/dev/null); do
    docker inspect --format '{{.Name}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$c" 2>/dev/null
  done
else
  echo 'docker: 未安装或 daemon 不可用'
fi

hr listeners
ss -ltnp 2>/dev/null | awk 'NR==1 || /LISTEN/' | head -40

hr 'top rss'
ps -eo pid,comm,rss --sort=-rss 2>/dev/null | head -6

hr fail2ban
if command -v fail2ban-client >/dev/null 2>&1; then
  fail2ban-client status 2>&1 | sed -n '1,6p'
  for j in $(fail2ban-client status 2>/dev/null | awk '/Jail list/{sub(/.*Jail list:[ \t]*/,""); print}' | tr ',' ' '); do
    [ -n "$j" ] || continue
    echo "-- jail: $j"
    fail2ban-client status "$j" 2>&1 | sed -n '1,12p'
  done
else
  echo 'fail2ban-client: 未安装'
fi

hr tls
if [ "$#" -eq 0 ]; then
  echo '未指定域名，跳过（调用时在 -- 之后追加域名）'
else
  for d in "$@"; do
    printf '%s -> ' "$d"
    echo | openssl s_client -connect 127.0.0.1:443 -servername "$d" 2>/dev/null \
      | openssl x509 -noout -subject -enddate 2>/dev/null | tr '\n' ' '
    echo
  done
fi
