# VPS 时间：北京时间 / Swap（Hermes 执行版）

用户不需要自己执行。用户说「把某台机器时间设成北京时间并同步 / 建个 Swap / 删除 Swap / 设 swappiness」时，Hermes 通过本 skill 走 SSH 在目标机执行。

## When to Use

- 时间同步、设置时区（统一北京时间 Asia/Shanghai）
- 查看 / 创建 / 删除 Swap，设置 swappiness

先按本 skill 拿别名与密钥；改动前先只读查看。

## 时间与时区（统一北京时间）

```bash
# 设为北京时间
timedatectl set-timezone Asia/Shanghai
timedatectl show -p Timezone --value

# 开启 NTP 并立即同步
timedatectl set-ntp true
if systemctl is-active --quiet chrony 2>/dev/null; then
  chronyc makestep
elif systemctl is-active --quiet systemd-timesyncd 2>/dev/null; then
  systemctl restart systemd-timesyncd
else
  apt-get update -qq && apt-get install -y chrony
  systemctl enable --now chrony && chronyc makestep
fi
sleep 1
timedatectl
```

判读：`Time zone` 必须是 `Asia/Shanghai`（CST, +0800），`System clock synchronized: yes`、`NTP service: active` 才算正常。

- 只改时区不会改时钟；必须同步就走上面整套。
- 时间同步服务存在不等于时钟准，最终看 `timedatectl` 的 `System clock synchronized`。

## Swap

### 先看现状

```bash
swapon --show
free -m
cat /proc/sys/vm/swappiness
df -m /
```

### 选多大

| 内存 | 推荐 Swap |
| --- | --- |
| ≤ 1G | 1G |
| 1G ～ 2G | 2G |
| > 2G | 4G |

- 最小可填 256MB；创建前确保磁盘可用 > 大小 + 256MB。
- Swap 只是内存不足时的兜底，不是加内存；经常用满要加内存或减服务。

### 创建 / 更换 `/swapfile`

```bash
SIZE_MB=1024   # 按上表或用户要求填写；这里是 1G 示例
# 若 /swapfile 正在使用先关闭：swapoff /swapfile
fallocate -l "${SIZE_MB}M" /swapfile 2>/dev/null || \
  dd if=/dev/zero of=/swapfile bs=1M count="$SIZE_MB" status=none
chmod 600 /swapfile
mkswap /swapfile
swapon /swapfile

# 更新 /etc/fstab（先备份，只保留一条 /swapfile）
cp -a /etc/fstab /root/fstab.bak.$(date +%Y%m%d-%H%M%S)
sed -i '\|^[[:space:]]*/swapfile[[:space:]]|d' /etc/fstab
[ -n "$(tail -c1 /etc/fstab 2>/dev/null)" ] && printf '\n' >> /etc/fstab
printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
swapon --show
```

- 失败时清理：`swapoff /swapfile 2>/dev/null; rm -f /swapfile`，不要把没成功创建的条目留在 fstab。
- 只操作 `/swapfile`，不要动其它 swap 分区/文件。

### 删除 `/swapfile`

确认用户要求后：

```bash
swapoff /swapfile 2>/dev/null || true
cp -a /etc/fstab /root/fstab.bak.$(date +%Y%m%d-%H%M%S)
sed -i '\|^[[:space:]]*/swapfile[[:space:]]|d' /etc/fstab
rm -f /swapfile
swapon --show
```

### swappiness

服务器常用 10～30，内存小或容易紧张用 30～60。

```bash
# 例：设为 10
sysctl -w vm.swappiness=10
cat > /etc/sysctl.d/99-vps-swap.conf <<'EOF'
# 由 Hermes 设置
vm.swappiness = 10
EOF
cat /proc/sys/vm/swappiness
```

## 验证与回报

- 时间：`timedatectl` 显示 Asia/Shanghai、`System clock synchronized: yes`
- Swap：`swapon --show` 出现 `/swapfile` 且大小正确；`free -m` 的 Swap 行有容量；`grep swapfile /etc/fstab` 只有一条
- swappiness：`cat /proc/sys/vm/swappiness` 等于设定值，且持久化文件存在
- 报结果时写清楚：时区/同步状态、当前 Swap 大小、swappiness、fstab 是否有条目

## 常见坑

- 先改时区不等于校时，时钟偏差看 NTP 服务状态。
- Swap 文件权限必须是 600，否则 `mkswap`/`swapon` 会拒绝。
- fstab 里不要留下重复的 `/swapfile` 行或失效旧行。
- 磁盘满时不要硬建 Swap；先看 `df -m /` 可用空间。
