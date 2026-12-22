# 线路劣化与跳板机中转配置（ProxyJump / ProxyCommand）

当直连某台目标 VPS 延迟高或晚高峰丢包严重时，可选用资产中具备优质回国/互联线路（如 CN2 GIA / 9929 / CMIN2）的受管节点作为 SSH 跳板机。

## When to Use

- 直连目标 VPS 延迟高、晚高峰丢包，需要选线路好的受管节点做 SSH 跳板（`add --jump` / ProxyJump / ProxyCommand）
- 「跳板配了但连不上」的三层排查、`-J` 不继承私钥、跳板未认证连接堆积
- 不适用：单机常规接入、改密钥或改端口——直接用 `ssh-vps.sh add` / `lock` / `port`

## 1. 使用脚本直接注册或绑定跳板机（推荐）

`ssh-vps.sh` 原生支持 `--jump` 参数，并会在 `status`（含 `--all`）、`lock`、`port`、`sync-key` 等使用 `-F /dev/null` 的无复用探针中自动把 `ProxyJump` 转译为无复用的 `ProxyCommand`（且后续执行 `port` 改端口或 `add` 更新时会自动保留块内的 `ProxyJump` 与其他自定义指令）：

```bash
# 注册或更新目标节点并绑定受管跳板别名（传 --jump none 可移除跳板）
bash $SKILL_DIR/scripts/ssh-vps.sh add <target_alias> <target_ip> --port <target_port> --user root --jump <jump_alias>
```

## 2. 客户端 SSH Config 标准写法

跳板机与目标机块内必须**各自显式声明 `IdentityFile`**（避免目标机漏配私钥回退走默认 agent 失败）：

```ssh-config
Host Jump-Node
  HostName <jump_ip>
  Port <jump_port>
  User root
  IdentityFile ~/.ssh/vps-keys/<jump_alias>
  IdentitiesOnly yes
  IdentityAgent /dev/null

Host Target-Node
  HostName <target_ip>
  Port <target_port>
  User root
  IdentityFile ~/.ssh/vps-keys/<target_alias>
  IdentitiesOnly yes
  IdentityAgent /dev/null
  ProxyJump Jump-Node
```

## 3. 单行命令行 `-J` 私钥不继承与 `:port` 解析陷阱

1. **`-J` 不继承 `-i`**：在终端执行单行命令 `ssh -J root@jump:port -i ~/.ssh/vps-keys/<target_alias> root@target` 时，`-i` **仅作用于目标机，不会自动传给 `-J` 跳板机**；若跳板机已关闭密码认证且未走 ssh-agent，会在第一跳直接报 `Permission denied (publickey)`。
2. **`ProxyCommand` 中目标地址不支持裸 `:port`**：`-J user@host:port` 支持冒号端口语法，但 `ssh ... -W '[%h]:%p' user@host:port` 会把 `host:port` 当作完整主机名并默认连 22 端口。构造 `ProxyCommand` 时必须拆分为 `-p <jump_port> user@<jump_ip>`（并使用 `-W '[%h]:%p'` 兼容 IPv6）：

```bash
ssh -o "ProxyCommand=ssh -F /dev/null -o ControlMaster=no -o ControlPath=none -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i ~/.ssh/vps-keys/<jump_alias> -p <jump_port> -W '[%h]:%p' root@<jump_ip>" \
    -F /dev/null -o ControlMaster=no -o ControlPath=none -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i ~/.ssh/vps-keys/<target_alias> -p <target_port> root@<target_ip>
```

## 4. 前置核验
启用跳板前，确保跳板机与目标机两端的 `~/.ssh/authorized_keys` 均已写入各自的本地公钥（跳板机写 `~/.ssh/vps-keys/<jump_alias>.pub`，目标机写 `~/.ssh/vps-keys/<target_alias>.pub`），且跳板机未禁用 `AllowTcpForwarding`（OpenSSH 默认为 `yes`，`-W %h:%p` 依赖此项）。

### 排查「跳板配了但连不上」的三层分离（阅读题，按顺序做）

1. **客户端解析层**：`ssh -G <target_alias>` 只看 `hostname / user / port / proxyjump` 四项。`proxyjump` 没出现，就是 `Host` 模式没匹配上（大小写、别名写法、`Include` 被前一个 `Host` 块吞掉——见 SKILL.md「Include 会继承前一个 Host 块的上下文」），不是网络问题。
2. **跳板到目标的连通层**：在跳板机上直接摸目标 SSH 端口并读 banner，
   `bash -c 'cat </dev/null >/dev/tcp/<target_ip>/<port>'` 通 + `head -c 40 <&3` 能读到 `SSH-2.0-…`，
   才算「链路可达」。卡在 `Connection timed out during banner exchange` 且跳板侧日志里能看到目标来源 IP 连着又断，说明 TCP 到手但握手被杀（中间设备/IP 级限速），不是密钥问题——先换端口或换路径，别反复重试烧连接。
3. **两端 sshd 策略层**：跳板与目标各跑 `sshd -T | grep -iE 'allowtcpforwarding|permitopen|gatewayports'`，两端都要 `allowtcpforwarding yes`。`permitopen` 只约束 `-L` 本地转发，**不影响 `-W` 搭桥**；`gatewayports` 是反向转发开关，与 ProxyJump 无关——不要把这两项当成故障点。

- **客户端报“半开连接 / 正在重连”**：这是客户端自判的超时，不代表目标机挂了。完整判读顺序（`bytes_sent:1701`、`MaxStartups`、指纹对齐、fail2ban 封禁）见 `references/client-key-repair.md`；跳板场景下先在跳板机上 `ss -tn | grep ':<SSH端口>'` 与 `pgrep -fc 'sshd: \[accepted\]'` 看是不是滞留连接把名额占了。

### 跳板机未认证连接堆积会拖垮正常登录

滞留的 `sshd: [accepted]`（未完成认证）会占 `MaxStartups` 名额（默认 `10:30:100`，未认证满 10 个开始丢），某客户端密钥失效后不停重试就能把跳板名额吃干净。取证与只清未认证连接的处置见 `references/client-key-repair.md`「清理滞留连接」；跳板上额外用这条找重试来源：

```bash
ss -tn | grep ':${SSH_PORT:-22}' | awk '{print $5}' | cut -d: -f1 | sort | uniq -c | sort -rn | head
```

### 跳板不要求搬密钥

目标机往往已经授权了同一把机群公钥。先做只读指纹比对（两端各 `ssh-keygen -lf <该文件>`，看 `SHA256:` 字符串是否一致），一致就无需任何密钥搬运；只有缺公钥时才追加。**绝不要求用户把私钥贴出来或拷到别处**——私钥只在它原本所在的那台机器上使用。

### 桌面端/图形客户端也在用这条链

图形客户端/桌面端 SSH 表单只传别名或 `user@host:port`、不带 `-F` 时，读的就是客户端默认 SSH 配置：`~/.ssh/config` 里的 `Include ~/.ssh/vps.config` + 目标块里的 `ProxyJump` 会自动生效，不需要在表单里额外配置跳板。Windows 客户端若不支持 ControlMaster，复用收益会受限。
