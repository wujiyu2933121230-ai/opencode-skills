# VPS DNS / IPv6 / 地址优先（Hermes 执行版）

用户不需要自己执行。用户说「给某台 VPS 设 DNS / 看下 DNS / 开关 IPv6 / 设 IPv4 或 IPv6 优先」时，Hermes 通过本 skill 的 SSH 通道在目标机执行。

## When to Use

- 设置系统 DNS（固定策略：主 Cloudflare，备用 Google）
- 查看 / 恢复原 DNS
- 查看、关闭、开启 IPv6
- 设置 IPv4 优先 / IPv6 优先 / 恢复默认地址优先（`/etc/gai.conf`）

先按本 skill 拿别名与密钥；每台先只读检查再改。

## DNS（固定混合策略：主 Cloudflare + 备 Google）

写入 `/etc/resolv.conf`：

```text
nameserver 1.1.1.1
nameserver 8.8.8.8
```

只在机器有 IPv6 默认路由（`ip -6 route show default` 有输出）时，再追加：

```text
nameserver 2606:4700:4700::1111
nameserver 2001:4860:4860::8888
```

顺序就是优先级：系统先用排第一的 Cloudflare，超时/连不上才轮到 Google。不要写重复的 IPv4/IPv6 地址。

### 备份与写入

```bash
# 首次修改前保存原始内容与软链接目标（保留 backup 目录约定）
mkdir -p /root/vps-backup
if [ ! -e /root/vps-backup/resolv.orig ] && [ ! -e /root/vps-backup/resolv.link ]; then
  if [ -L /etc/resolv.conf ]; then
    readlink /etc/resolv.conf > /root/vps-backup/resolv.link
    cp -L /etc/resolv.conf /root/vps-backup/resolv.orig
  else
    cp -a /etc/resolv.conf /root/vps-backup/resolv.orig
  fi
fi

HAS_V6=0
ip -6 route show default 2>/dev/null | grep -q . && HAS_V6=1
rm -f /etc/resolv.conf
{
  echo '# 由 Hermes 设置：主 Cloudflare，备 Google'
  echo 'nameserver 1.1.1.1'
  echo 'nameserver 8.8.8.8'
  if [ "$HAS_V6" = 1 ]; then
    echo 'nameserver 2606:4700:4700::1111'
    echo 'nameserver 2001:4860:4860::8888'
  fi
} > /etc/resolv.conf
chmod 644 /etc/resolv.conf
command -v resolvectl >/dev/null 2>&1 && resolvectl flush-caches >/dev/null 2>&1 || true
getent hosts deb.debian.org
```

### 恢复原 DNS

```bash
if [ -e /root/vps-backup/resolv.link ]; then
  rm -f /etc/resolv.conf
  ln -s "$(cat /root/vps-backup/resolv.link)" /etc/resolv.conf
  rm -f /root/vps-backup/resolv.link
elif [ -e /root/vps-backup/resolv.orig ]; then
  cp -a /root/vps-backup/resolv.orig /etc/resolv.conf
  rm -f /root/vps-backup/resolv.orig
else
  echo '没有 DNS 备份'
fi
```

注意：如果机器由 NetworkManager / dhclient 管理，重启或续租后可能把 `/etc/resolv.conf` 改回 DHCP 下发的 DNS（systemd-resolved 的 stub 链接被替换属于正常）；判活用 `getent hosts deb.debian.org`，发现被改回就重新写入一次并告知用户。

## IPv6 开关

查看：

```bash
cat /proc/sys/net/ipv6/conf/all/disable_ipv6
ip -6 addr show scope global
```

**关闭前先确认不会断掉当前 SSH 连接**：如果管理连接/用户业务依赖 IPv6（例如 v6-only 机器或 `ssh` 走的是 IPv6），关闭会立刻失联；先看 `ss -tnp | grep sshd` 和公网 IPv6 地址，必要时先问用户。

关闭：

```bash
cat > /etc/sysctl.d/99-vps-ipv6.conf <<'EOF'
# 关闭 IPv6
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
EOF
sysctl -p /etc/sysctl.d/99-vps-ipv6.conf
```

开启：

```bash
rm -f /etc/sysctl.d/99-vps-ipv6.conf
sysctl -w net.ipv6.conf.all.disable_ipv6=0
sysctl -w net.ipv6.conf.default.disable_ipv6=0
sysctl -w net.ipv6.conf.lo.disable_ipv6=0
```

关闭前把原 `disable_ipv6` 值记下来；如果机器上有别处写的 `disable_ipv6=1`，还需检查 `/etc/sysctl.conf` 与 `/etc/sysctl.d/` 是否有同名项。

## 地址优先（/etc/gai.conf）

默认系统 IPv6 优先（同一域名同时有 A 和 AAAA 时先返回 IPv6）。

- 先备份：`cp -a /etc/gai.conf /root/vps-backup/gai.conf.orig`（首次）
- **IPv4 优先**：追加一行
  ```text
  precedence ::ffff:0:0/96  100
  ```
- **IPv6 优先 / 恢复默认**：删掉或注释上面那行 `precedence ::ffff:0:0/96 100`，或还原备份

生效范围：glibc 程序的新解析（对之后新启动的程序生效），不需要重启系统；验证用 `getent ahosts <双栈域名>` 看返回顺序。

## 验证

```bash
cat /etc/resolv.conf
ip -6 route show default
getent hosts deb.debian.org
cat /proc/sys/net/ipv6/conf/all/disable_ipv6
grep -n 'precedence' /etc/gai.conf
getent ahosts deb.debian.org | head -5
```

- 改完 DNS 后 `getent` 必须能解析；不能解析要立即恢复备份。
- 报结果要分开写清楚：DNS 实际写的行、是否有 IPv6 默认路由、当前 IPv6 开关、当前地址优先。

## 常见坑

- 只看 `nameserver` 行就宣称 IPv6 DNS 生效不够：无 IPv6 默认路由时只写 IPv4。
- 关闭 IPv6 可能断开 IPv6 SSH / 业务连接，先确认再动手。
- `/etc/gai.conf` 修改只影响走系统解析库的程序，不改变 DNS 服务器本身。
