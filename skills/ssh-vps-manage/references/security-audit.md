# 安全巡检、fail2ban 与 authorized_keys 审计

**重装/续费重建后必须整篇重跑**：云镜像会把加固冲掉，而且镜像自带的 `/etc/ssh/sshd_config.d/50-cloud-init.conf` 常把 `PasswordAuthentication` 写回 `yes`，`lock` 过的机器看起来仍是 key-only 只是因为 drop-in 被 cloud-init 重写过。判据三件套：`uptime -s` 恰等于台账里的到期/续费日、SSH 回落默认 22、磁盘用量与全新装机不一致 → 就是重建过，不是被人动过。

## 1. 安全巡检（排查异常登录与可疑进程）

在同一个工具调用轮次中对每台受管 VPS 并行执行只读探测（一条命令取全，不要分七八次登录）：

```bash
ssh -F ~/.ssh/vps.config <alias> "
journalctl -u ssh -u sshd --since '7 days ago' 2>/dev/null | grep -c 'Failed\|Invalid' || echo 0   # 失败登录
who; last -n 5 2>/dev/null || echo 'last unavailable'                                              # 会话与历史
ss -tlnp 2>/dev/null | awk 'NR>1{print \$4, \$6}'                                                   # 监听端口（必须带 -p）
ps aux --sort=-%cpu | head -6                                                                       # 可疑进程
wc -l < ~/.ssh/authorized_keys; \
  sed -E 's/(AAAA[A-Za-z0-9+\/=]+)/<key>/' ~/.ssh/authorized_keys                                   # 密钥只留注释，不落全文
sshd -T 2>/dev/null | grep -iE '^(port|passwordauthentication|kbdinteractiveauthentication|permitrootlogin|pubkeyauthentication)'
for u in fail2ban apt-daily.timer apt-daily-upgrade.timer; do printf '%-22s %s\n' \$u \"\$(systemctl is-active \$u 2>/dev/null || echo absent)\"; done
ls -d /opt/1panel 2>/dev/null || echo 'no 1panel'; uptime -s                                        # 面板/组件、开机时刻
```

### 综合判读标准
- `失败登录 0 + 密码认证关闭` = **未见暴力破解迹象**（非标加固端口本身公网扫描噪声低，0 次失败仅说明扫描噪声少，**不能单独证明机器安全**，必须结合以下各项综合判断）。
- `who` / `last`：来源必须全部是已知受控出口（主控出口、个人常用出口、自有跳板机）。**不认识的 IPv6 段不要当场定性为入侵**：同机房同 /64 段（与机器自身地址前缀相同）通常是商家控制台或同主机的另一台机器；把清单原样交给用户确认，比自行下结论有用。
- `authorized_keys` 与进程列表：核查是否有未登记的陌生公钥或未知高占用二进制进程。机器上跑着编排器 / 监控 agent（如 `自建 agent`、`监控 agent`）属本人组件，但要顺带记下它们监听的端口，改端口或加固后用它判断“是不是我把它搞断了”。


## 2. 批量安全加固（fail2ban + 自动安全更新 + last 补全）

并行对目标机器执行安装与启用（`timeout=120`）：

```bash
ssh -F ~/.ssh/vps.config <alias> 'bash -s' <<'REMOTE'
set -e
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
  fail2ban util-linux unattended-upgrades
systemctl enable --now fail2ban
printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' \
  > /etc/apt/apt.conf.d/20auto-upgrades
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
echo "OK: fail2ban + unattended-upgrades enabled"
REMOTE
```

### fail2ban 日志源验证（装完必查，防静默失明）
Debian 12+ 默认不装 `rsyslog`，SSH 日志仅写入 `journald`，`/var/log/auth.log` 为空或不存在。若 `jail.local` 仍指向 `/var/log/auth.log`，`fail2ban` 虽显示 running 却永远 `0 failed / 0 banned`。
1. **验证**：
   - `fail2ban-client status sshd` 检查 `Journal matches` 或 `File list`。
   - `fail2ban-regex systemd-journal[journalflags=1] 'sshd[mode=normal]'` 实测规则命中。
2. **修复**：
   - 在 `/etc/fail2ban/jail.d/sshd-systemd.local` 的 `[sshd]` 段设置 `enabled = true`、`backend = systemd`（删掉 `logpath`）。
   - 将主控机与自有 VPS 出口 IP 加入 `ignoreip = 127.0.0.1/8 ::1 <受控IP列表>`，防止并发巡检触发误封。
   - 执行 `fail2ban-client reload && fail2ban-client status sshd` 复验。

### fail2ban 假活排查（服务状态不等于会拦截）

`systemctl is-active fail2ban` 只说明进程活着。见过三种“假护体”，后两种最贵：
0. **journalmatch 写 `_COMM=sshd` + 默认 mode=normal → 计数恒 0**（OpenSSH 9.8+/Debian 13 最常见）：per-connection 进程是 `sshd-session`，`_COMM=sshd` 一行都收不到；且 key-only 机器的攻击形态是 `Connection closed by authenticating user root … [preauth]`，normal 模式把它标成 NOFAIL。症状：`Total failed` 涨或不涨都无所谓，`Total banned` 常年 0，但 `journalctl -u ssh` 里每天几千条 preauth 断开。判据：`journalctl -u ssh -o verbose --since -24h | grep '^ *_COMM=' | sort | uniq -c`（几乎全是 sshd-session）+ `fail2ban-regex "systemd-journal[journalflags=1]" "sshd[mode=aggressive]"` 对比 normal 的 matched 数。修法：jail 里 `journalmatch = _SYSTEMD_UNIT=ssh.service`（不带 `_COMM`）、`filter = sshd[mode=aggressive]`、`findtime = 1h`，ignoreip 加主控出口 IPv4。
1. **crash-loop**：`ActiveState=failed`。`journalctl -u fail2ban -n 20` 里出现 `Failed during configuration: Have not found any log file for sshd jail` 就是 jail 里写了 `logpath=/var/log/auth.log`——Debian 12 不装 rsyslog，该文件不存在，服务会从开机起反复重启退出。
2. **跑着但永远 0 failed / 0 banned**：同上原因但服务没死（旧版 fail2ban 降级为警告）。
3. **跑着、计数也在涨，但防火墙一条规则都没有**：`banaction = nftables` 而机器上根本没装 `nft` 命令——封禁只记在 fail2ban 内部账上。
4. **正则明明匹配、`Total failed` 恒 0：日志时间戳时区与服务写入时区不一致**。服务把时间戳写成 UTC（Caddy 的 JSON `ts` 就是 UTC，nginx/自建应用也常如此），而 fail2ban 对**不带时区后缀**的串按**主机时区**解析：Asia/Shanghai 的机器上，刚写下的命中被判成 8 小时前，直接落在 `findtime` 之外被丢弃，而 `fail2ban-regex` 的 `Date template hits` 照样报有计数——Date hits 只证明能解析出时间，不证明时间落在窗口内。判据：`date -u` 与日志里最新时间戳比对，差一个时区偏移就是它。修法：jail 加 `logtimezone = UTC`（fail2ban ≥1.1，`fail2ban-client get <jail> logtimezone` 回读，`-t` 通过后 `reload`），或让服务日志带显式时区后缀。

修法与复验：
```bash
# 统一改成 journald 源，删掉 logpath
cat > /etc/fail2ban/jail.d/sshd-systemd.local <<EOF
[sshd]
enabled = true
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
ignoreip = 127.0.0.1/8 ::1 <主控/自有出口>
EOF
command -v fail2ban-client >/dev/null || apt-get install -y fail2ban
command -v nft >/dev/null || apt-get install -y nftables   # banaction 是 nftables 就必须有 nft
systemctl reset-failed fail2ban; systemctl enable --now fail2ban
fail2ban-client status sshd | grep -E 'Journal matches|Total failed|Total banned'
```
不 `reset-failed` 会一直显示 failed；`Journal matches` 应回显 `_SYSTEMD_UNIT=sshd.service + _COMM=sshd`（个别镜像登记为 `ssh.service`，同样有效）。

### 封禁落表实测（只证明 action 路径，不证明会检测）

**这一节验的是「封了之后防火墙真写规则」，它完全绕过 filter**：`banip` 直调 action，所以即使正则永不匹配、日志时区错位、`Total failed` 恒 0，下面这一步照样全绿。要证明「会拦攻击」必须再补一条 detection 证据：从一个不在 `ignoreip` 的来源在 `findtime` 内连打 > `maxretry` 次失败请求（401/403/密码错都行），确认 `Total failed` 到阈值、`Banned IP list` 出现该 IP、后续请求被打成 `000`/空响应；随后 `unbanip` 并复核规则归零。没有这条证据，报告里只能写「action 可用」，不能写「防护已生效」。
用 TEST-NET-3 保留地址，不会误伤真实主机：
```bash
IP=203.0.113.66
fail2ban-client set sshd banip $IP; sleep 1
nft list ruleset 2>/dev/null | grep -c "$IP"       # 二选一为 1
 iptables-save    2>/dev/null | grep -c "$IP"
fail2ban-client set sshd unbanip $IP; sleep 1
nft list ruleset | grep -c "$IP"; iptables-save | grep -c "$IP"   # 必须都是 0
```
**两个后端都要查**：同为 “debian + fail2ban” 的机器，有的 `banaction` 是 `nftables`（规则落在 `table inet f2b-table`），有的是 `iptables-multiport`（落 `iptables-save` 里的 `f2b-sshd` 链），只查 nft 会把后者误判成假封禁。`Total banned` 涨了而两个 grep 都是 0 = 假封禁。

**还要核端口**：规则里的 `dport` 必须是真实的 SSH 端口。jail 不写 `port` 时默认 `ssh`(22)，SSH 改过端口的机器上会得到 `tcp dport 22 … reject` / `--dports 22 -j f2b-sshd`——status 全绿、IP 在 banned list，实际一点不拦（被“封”的 IP 继续连，`fail2ban.filter Found …` 持续刷）。补 `port = <ssh_port>` 后**reload 不会重建已存在的规则**：nft 后端要 `nft delete table inet f2b-table`、iptables 后端要删 INPUT 里的 `-j f2b-sshd` 跳转与旧链，再 `banip` 一次触发 `actionstart`，然后确认规则里的端口是 `sshd -T` 显示的当前端口；删表/删链前先把 `Banned IP list` 记下来，重建后逐个 `banip` 补回。

### 分散式爆破要让 findtime 跟得上
默认 `maxretry 5 / findtime 10m` 对慢速爆破永不触发：同一 IP 一周几十次、间隔十几分钟，`Total failed` 一直涨而 `Total banned` 恒为 0。先看集中度再调参：
```bash
journalctl -u ssh -u sshd --since '7 days ago' | grep -oE 'from [0-9a-fA-F:.]+' | awk '{print $2}' | sort | uniq -c | sort -rn | head
```
同一 /24 多 IP 轮着打就把 `findtime` 放宽到 `1h`（`fail2ban-client get sshd findtime` 复验）；仍持续则上第 4 节成段封禁。

## 4. 成段封禁与开机持久化（nft blocklist）

- **别 enable 系统 `nftables.service`**：`/etc/nftables.conf` 顶部常带 `flush ruleset`，enable 后开机会冲掉全部运行期规则集（包括 fail2ban 的 `f2b-table`）与商家/容器留下的表。用独立表和独立 oneshot service。
- 建 `inet blocklist` 表，input chain 用 `priority -150`（早于 filter 的 0，进包最先判），规则 `ip saddr @blocked drop`。
- **`.nft` 文件必须写成幂等 add/flush 形式**：`table inet blocklist { ... }` 这种声明式写法每 `nft -f` 一次就往 chain 里追加一条重复 `drop`（连下两次就是两条，功能不变但会一直堆）。
```bash
# /etc/nftables-blocklist.nft
add table inet blocklist
add set inet blocklist blocked { type ipv4_addr; flags interval; }
flush set inet blocklist blocked
add element inet blocklist blocked { <CIDR> }
add chain inet blocklist input { type filter hook input priority -150; policy accept; }
flush chain inet blocklist input
add rule inet blocklist input ip saddr @blocked drop
```
- service：`Type=oneshot`、`RemainAfterExit=yes`、`ExecStart=/usr/sbin/nft -f /etc/nftables-blocklist.nft`、`WantedBy=multi-user.target`，`systemctl enable --now`。复验：`systemctl restart` 后 `nft list chain inet blocklist input | grep -c 'drop'` 仍为 1。
- **`ignoreip` 要同时装「本机公网 IP」与「操作者出口 IP」**：本机公网 IP 是自测经 hairpin 回来的来源，操作者出口才是自动化脚本/面板重试连续登错的来源；只写前者时 `maxretry` 一次就能把用户自己锁满 `bantime`。两侧都用 `fail2ban-client get <jail> ignoreip` 回读确认。
- 段封是钝器：交付时把封的段、理由、恢复方法（`nft delete table inet blocklist`）一并告知，不要默认它永远合适。

## 3. authorized_keys 审计与白名单原子清理

### 查看授权密钥与密码登录状态
并行对所有机器执行：
```bash
ssh -F ~/.ssh/vps.config <alias> "cat ~/.ssh/authorized_keys && echo '---' && sshd -T | grep -iE '^(password|kbdinteractive)authentication'"
```
期望认证状态：`passwordauthentication no`、`kbdinteractiveauthentication no`、`permitrootlogin prohibit-password`（`sshd -T` 会回显成 `without-password`，等价）。

### 两个必做的收尾验证
1. **改的是“已经在设这个键”的那个 drop-in，不是新建一个**。想用 `61-xxx.conf` 覆盖 `60-xxx.conf` 里的 `PermitRootLogin` 是无效的：sshd 对同一关键字取**首个**读到的值，序号更大反而被忽略，`sshd -T` 仍然回显旧值。要么直接改已有文件那一行，要么用序号更小的文件名。改完 `sshd -t` → `systemctl reload ssh` → 再用 `-o ControlMaster=no -o ControlPath=none` 登一次并回读 `sshd -T`。
2. **别只信 `sshd -T`，真去用密码登一次**：
   ```bash
   ssh -F ~/.ssh/vps.config <alias> -o ControlMaster=no -o ControlPath=none \
       -o PreferredAuthentications=password -o PubkeyAuthentication=no -o BatchMode=yes true
   # 期望输出：Permission denied (publickey).
   ```
   拿到 `Permission denied (publickey)` 才算密码路径真的堆死；回显出 `password` 或提示输密码，就是 drop-in 没改对。

### 清退授权条目之前先按登录日志归因归属

表里一条没见过的 ed25519 不等于入侵残留——它很可能就是用户自己另一台电脑（Windows 桌面版、笔记本）正在用的那把。归因只靠日志，不靠印象：把近 7 天 sshd 日志里每条 `Accepted publickey` 行的 `SHA256:<指纹>` 与来源 IP 列出来，再把表里每个条目的指纹逐一对齐；指纹对得上的那一条，就是那台机器在用的。注释里的 `用户@主机名`（如 `27627@DESKTOP-XXXX`）是第二重证据，能对上用户机器名的就是用户设备。

约定：
- 近期有成功登录记录 + 注释是用户机器名 → **默认保留**，先问一句“这个出口是不是你自己的电脑”再决定。
- 从无成功登录记录 + 用户明确说不认识 → 可清。
- **清完当场验三件事**：全新连接（带 `-o ControlMaster=no -o ControlPath=none`）能登；该机 fail2ban 未把受害出口关进去（关了要用 `unbanip` 放出来）；评估是否需把该出口补进 `ignoreip`。

**归因失误的典型症状链**：被清的那把正在用时，对方客户端会不停重连并报“半开连接”，跳板与目标机上挂出一批停在 accepted、未完成认证的 sshd 子进程；若该机 `MaxStartups` 为默认值，前几个未认证连接就能把名额吃满，后续连接被直接丢包，正常登录一起遭殃。看到这串现象先回看刚改过的登录配置，而不是先查线路（详见 `references/jump-host.md`）。

### 白名单规则与 1Panel 兼容约定
- **严禁使用 `echo '<pubkey>' > ~/.ssh/authorized_keys` 直接覆盖**：一是非原子写入易损坏文件；二是会误删受管面板自身注入的密钥。
- **已安装 1Panel 的机器**（存在 `/opt/1panel` 或 `1pctl`）：1Panel 安装时会在 `authorized_keys` 中注入供面板 Web 终端连接本机使用的密钥（注释字段常形如 `panel@example.com`，仅作注释标识而非外部域名）。清理陌生或重复密钥时**必须将该面板密钥纳入白名单保留**，否则面板内置终端会失效。

### 安全原子更新与非复用验证流程
1. 在远端备份原文件为 `~/.ssh/authorized_keys.bak.<timestamp>`。
2. 用 `mktemp` 在 `~/.ssh/` 同目录生成临时文件，写入主控公钥（`~/.ssh/vps.pub`）及白名单条目（如已装 1Panel 机器上的面板密钥），校验非空且 `chmod 600` 后 `mv` 原子替换。
3. **强制非复用登录复验**：立即在本地加 `-o ControlMaster=no -o ControlPath=none`（或运行 `ssh-vps.sh status <alias>`）建立全新连接验证；若失败，立即在现有会话还原 `.bak.<timestamp>`。

```bash
PUBKEY_Q="$(printf '%q' "$(cat ~/.ssh/vps.pub)")"
ssh -F ~/.ssh/vps.config <alias> "bash -s -- $PUBKEY_Q" <<'REMOTE'
set -euo pipefail
MANAGED_PUB="$1"
AK="$HOME/.ssh/authorized_keys"
TS="$(date +%Y%m%d%H%M%S)"
cp -p "$AK" "${AK}.bak.${TS}"

TMP_AK="$(mktemp "$HOME/.ssh/.authorized_keys.tmp.XXXXXX")"
trap 'rm -f "$TMP_AK"' EXIT

{
  printf '%s\n' "$MANAGED_PUB"
  # 已安装 1Panel 的机器保留其本地终端自注入密钥
  if [ -d /opt/1panel ] || command -v 1pctl >/dev/null 2>&1; then
    grep -E 'root@a\.baidu\.com' "$AK" || true
  fi
} | awk 'NF && !seen[$0]++' > "$TMP_AK"

[ -s "$TMP_AK" ] || { echo "ERROR: empty whitelist output, aborting" >&2; exit 1; }
chmod 600 "$TMP_AK"
mv -f "$TMP_AK" "$AK"
echo "OK: updated authorized_keys (backup: ${AK}.bak.${TS})"
REMOTE

# 强制绕过 ControlMaster 复验真实公钥认证，失败则立刻还原最新备份
if ! bash ~/.hermes/skills/ssh-vps-manage/scripts/ssh-vps.sh status <alias>; then
  ssh -F ~/.ssh/vps.config <alias> 'bak=$(ls -1t ~/.ssh/authorized_keys.bak.* | head -1) && [ -n "$bak" ] && mv -f "$bak" ~/.ssh/authorized_keys'
  echo "FAIL: fresh key login failed; restored backup" >&2
fi
```
