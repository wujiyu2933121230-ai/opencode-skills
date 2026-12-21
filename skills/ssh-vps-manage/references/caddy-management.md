# Caddy 管理

在 Debian / Ubuntu VPS 上用 Caddy 托管反向代理、静态网站和自动 HTTPS，以及排查站点不通、证书失败、端口占用。

## When to Use

- 安装 / 更新 Caddy（官方 apt 源）
- 查看站点、添加反向代理、添加静态网站、删除站点
- 校验并重载 Caddyfile、查看日志、排查 80/443 或证书问题
- 从 nginx / OpenResty / 1Panel 迁移到 Caddy（迁移前先备份原配置并核对域名与证书清单）

## 前置检查

```bash
ss -ltnp | grep -E ':(80|443)\b'      # 80/443 是否被 nginx/openresty/其它进程占用
dig +short 域名                          # 域名 A/AAAA 是否指到本机
```

- 普通自动 HTTPS（HTTP-01）要求：域名解析到本机、80 端口外网可达。
- 服务器防火墙 / 云安全组需放行 80 和 443（UFW：`ufw allow 80,443/tcp`）。
- 迁移场景先停掉占 80/443 的旧服务并保留回滚，不要两个服务同时抢端口。

## 安装 / 更新（官方源）

```bash
apt-get update
apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl gnupg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
  | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' \
  -o /etc/apt/sources.list.d/caddy-stable.list
apt-get update && apt-get install -y caddy
systemctl enable --now caddy
caddy version
```

- 只由 systemd 托管，不要同时运行 `caddy start` 或手工再起一个 caddy。
- 默认配置文件：`/etc/caddy/Caddyfile`。

## 查看状态与站点

```bash
systemctl is-active caddy
caddy version
awk '/^[^[:space:]#].*\{/ {print $1}' /etc/caddy/Caddyfile | grep -v '^{'
journalctl -u caddy -n 50 --no-pager
```

修改 Caddyfile 前先备份：

```bash
cp -a /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak.$(date +%Y%m%d-%H%M%S)
```

## 添加反向代理

先确认域名没有重复，再追加配置块：

```bash
grep -qE "^[[:space:]]*app\.example\.com[[:space:]]*\{" /etc/caddy/Caddyfile && echo "已存在" || \
cat >> /etc/caddy/Caddyfile <<'EOF'

app.example.com {
    reverse_proxy 127.0.0.1:3000
}
EOF
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile && systemctl reload caddy
```

- 上游在本机时写 `127.0.0.1:端口`；注意上游服务是否只绑了 `127.0.0.1`（Caddy 与它在同一主机，能直连）。

## 添加静态网站

```bash
mkdir -p /var/www/site.example.com
# 如需占位页：echo '<h1>ok</h1>' > /var/www/site.example.com/index.html
cat >> /etc/caddy/Caddyfile <<'EOF'

site.example.com {
    root * /var/www/site.example.com
    file_server
}
EOF
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile && systemctl reload caddy
```

## 删除站点

按块删除（支持块内多行配置），删完必须校验再重载：

```bash
DOMAIN=app.example.com
cp -a /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak.$(date +%Y%m%d-%H%M%S)
awk -v d="$DOMAIN" '
  !skip && $1 == d && index($0, "{") { skip = 1; depth = 0 }
  skip {
    o = gsub(/\{/, "{"); c = gsub(/\}/, "}"); depth += o - c
    if (depth <= 0) skip = 0
    next
  }
  { print }
' /etc/caddy/Caddyfile > /tmp/Caddyfile.new
mv /tmp/Caddyfile.new /etc/caddy/Caddyfile
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile && systemctl reload caddy
```

如果校验失败，从刚生成的 `.bak.*` 恢复，不要 reload。

## 校验与重载

```bash
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
systemctl reload caddy
systemctl is-active caddy
curl -sSI https://域名 | head -1
```

- `systemctl reload` 不会中断现有连接；校验失败时 Caddy 继续跑旧配置。
- 改完一定验证：`is-active` 为 active，且 `curl` 返回预期状态码。

## HTTPS / 证书

- 默认自动申请 Let's Encrypt（HTTP-01）：只要域名 A/AAAA 指向本机、80 端口外网可达，Caddy 会自动签发和续期。
- 使用 Cloudflare 橙云代理时 HTTP-01 会失败：改灰云（DNS only）后再重试，或用已有证书：

```caddyfile
app.example.com {
    tls /path/cert.pem /path/key.pem
    reverse_proxy 127.0.0.1:3000
}
```

- 查证书问题：`journalctl -u caddy -n 100 --no-pager | grep -iE 'acme|tls|certificate|error'`。
- 证书/私钥权限：私钥 `600`，证书 `644`。

## 常见故障

| 现象 | 先查什么 | 处理 |
| --- | --- | --- |
| 80/443 起不来 | `ss -ltnp \| grep -E ':(80\|443)\b'` | 停掉 nginx / openresty / 1Panel-openresty 等占用进程 |
| Caddyfile 报错 | `caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile` | 看报错行号；恢复 `.bak` 后重新改 |
| 站点重复 / ambiguous site definition | `grep -n '域名 {' /etc/caddy/Caddyfile` | 同名站点只能存在一个块 |
| 反代 502 | `ss -ltnp \| grep 端口`、`curl -sS http://127.0.0.1:端口` | 上游没监听、只绑容器内 127.0.0.1、或端口写错 |
| 证书签发失败 | `journalctl -u caddy -n 80`；`dig +short 域名`；`ufw status` | 改灰云、放行 80、确认域名指到本机 |
| 重载后站点没变化 | `systemctl is-active caddy` | reload 失败时旧配置仍在跑；先看 validate 输出 |

## 验证（改完必须做）

1. `caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile` 通过
2. `systemctl reload caddy` 后 `systemctl is-active caddy` 为 active
3. `curl -sSI https://域名` 返回 200/301/302/308 等预期状态码
4. 出错时可查 `journalctl -u caddy -n 50 --no-pager` 或恢复 Caddyfile 备份
