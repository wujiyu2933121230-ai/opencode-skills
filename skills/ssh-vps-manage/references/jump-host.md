# 线路劣化与跳板机中转配置（ProxyJump / ProxyCommand）

当直连某台目标 VPS 延迟高或晚高峰丢包严重时，可选用资产中具备优质回国/互联线路（如 CN2 GIA / 9929 / CMIN2）的受管节点作为 SSH 跳板机。

## 1. 使用脚本直接注册或绑定跳板机（推荐）

`ssh-vps.sh` 原生支持 `--jump` 参数，并会在 `status`（含 `--all`）、`lock`、`port`、`sync-key` 等使用 `-F /dev/null` 的无复用探针中自动把 `ProxyJump` 转译为无复用的 `ProxyCommand`（且后续执行 `port` 改端口或 `add` 更新时会自动保留块内的 `ProxyJump` 与其他自定义指令）：

```bash
# 注册或更新目标节点并绑定受管跳板别名（传 --jump none 可移除跳板）
bash ~/.hermes/skills/ssh-vps-manage/scripts/ssh-vps.sh add <target_alias> <target_ip> --port <target_port> --user root --jump <jump_alias>
```

## 2. 客户端 SSH Config 标准写法

跳板机与目标机块内必须**各自显式声明 `IdentityFile`**（避免目标机漏配私钥回退走默认 agent 失败）：

```ssh-config
Host Jump-Node
  HostName <jump_ip>
  Port <jump_port>
  User root
  IdentityFile ~/.ssh/vps
  IdentitiesOnly yes
  IdentityAgent /dev/null

Host Target-Node
  HostName <target_ip>
  Port <target_port>
  User root
  IdentityFile ~/.ssh/vps
  IdentitiesOnly yes
  IdentityAgent /dev/null
  ProxyJump Jump-Node
```

## 3. 单行命令行 `-J` 私钥不继承与 `:port` 解析陷阱

1. **`-J` 不继承 `-i`**：在终端执行单行命令 `ssh -J root@jump:port -i ~/.ssh/vps root@target` 时，`-i` **仅作用于目标机，不会自动传给 `-J` 跳板机**；若跳板机已关闭密码认证且未走 ssh-agent，会在第一跳直接报 `Permission denied (publickey)`。
2. **`ProxyCommand` 中目标地址不支持裸 `:port`**：`-J user@host:port` 支持冒号端口语法，但 `ssh ... -W '[%h]:%p' user@host:port` 会把 `host:port` 当作完整主机名并默认连 22 端口。构造 `ProxyCommand` 时必须拆分为 `-p <jump_port> user@<jump_ip>`（并使用 `-W '[%h]:%p'` 兼容 IPv6）：

```bash
ssh -o "ProxyCommand=ssh -F /dev/null -o ControlMaster=no -o ControlPath=none -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i ~/.ssh/vps -p <jump_port> -W '[%h]:%p' root@<jump_ip>" \
    -F /dev/null -o ControlMaster=no -o ControlPath=none -o IdentityAgent=/dev/null -o IdentitiesOnly=yes -i ~/.ssh/vps -p <target_port> root@<target_ip>
```

## 4. 前置核验
启用跳板前，确保跳板机与目标机两端的 `~/.ssh/authorized_keys` 均已写入同一把本地公钥（`~/.ssh/vps.pub`），且跳板机未禁用 `AllowTcpForwarding`（OpenSSH 默认为 `yes`，`-W %h:%p` 依赖此项）。

### 排查「跳板配了但连不上」的三层分离（阅读题，按顺序做）

1. **客户端解析层**：`ssh -G <target_alias>` 只看 `hostname / user / port / proxyjump` 四项。`proxyjump` 没出现，就是 `Host` 模式没匹配上（大小写、别名写法、`Include` 被前一个 `Host` 块吞掉——见 SKILL.md「Include 会继承前一个 Host 块的上下文」），不是网络问题。
2. **跳板到目标的连通层**：在跳板机上直接摸目标 SSH 端口并读 banner，
   `bash -c 'cat </dev/null >/dev/tcp/<target_ip>/<port>'` 通 + `head -c 40 <&3` 能读到 `SSH-2.0-…`，
   才算「链路可达」。卡在 `Connection timed out during banner exchange` 且跳板侧日志里能看到目标来源 IP 连着又断，说明 TCP 到手但握手被杀（中间设备/IP 级限速），不是密钥问题——先换端口或换路径，别反复重试烧连接。
3. **两端 sshd 策略层**：跳板与目标各跑 `sshd -T | grep -iE 'allowtcpforwarding|permitopen|gatewayports'`，两端都要 `allowtcpforwarding yes`。`permitopen` 只约束 `-L` 本地转发，**不影响 `-W` 搭桥**；`gatewayports` 是反向转发开关，与 ProxyJump 无关——不要把这两项当成故障点。

- **客户端报“半开连接 / 正在重连”的判读顺序**：这是客户端自己判的超时，不代表目标机挂了。① 目标机 `uptime` 与 `ss -ltnp | grep <port>` 正常，先排除服务端故障；② 跳板机上看 `ss -tn | grep <port>` 的来源 IP 会话状态、`pgrep -af 'sshd: \[accepted\]'` 数未认证进程；③ `ss -tin` 看这些连接是否停在 `bytes_sent:1701`——1701 字节 = banner 与 KEXINIT 已交换完、后续 KEX 包到不了，说明**认证阶段卡死**而不是链路不通；④ `journalctl -u ssh | grep -c 'past MaxStartups'`，`maxstartups 10:30:100` 下第 11 个未认证连接被直接丢，形成“越连越连不上”的正反馈。**最常见的根因是刚改过登录授权表、客户端那把钥匙已不在表里**（参见 `references/security-audit.md` 的「清理授权条目之前先按登录日志归因归属」）：先回看本机最近动过的登录配置，再拿日志里 `Accepted publickey … SHA256:<fp>` 的指纹与表现存条目的指纹对齐，而不是先去查线路。同时查 `fail2ban-client status sshd` 的封禁列表——客户端不停止重试很容易把自己的出口 IP 摔进黑名单（`nft list ruleset` 里能看到被 reject 的包计数），封了就 `unbanip`，并判断是否要把它加进 `ignoreip`。

### 跳板机未认证连接堆积会拖垮正常登录

跳板机上滞留的 `sshd: [accepted]`（未完成认证）进程会占 `MaxStartups` 名额，属于自伤式故障：某台客户端的密钥失效后会不停重试，几条残连接就能把跳板连接名额吃不干净。现场取证：
```bash
ss -tn | grep ':${SSH_PORT:-22}' | awk '{print $5}' | cut -d: -f1 | sort | uniq -c | sort -rn | head
pgrep -af 'sshd: \[accepted\]' | wc -l
for p in $(pgrep -f 'sshd: \[accepted\]'); do ps -o pid=,etime= -p $p; done
sshd -T | grep -E 'maxstartups|logingracetime'
```
处置：先修根因（恢复对方的登录凭据），再考虑清理滞留进程——只清理停在 accepted 且存活时长超过 `LoginGraceTime` 的，**不动带 `[net]` 且已有正向数据流的会话**。清完复验 `ss -tn | grep ':${SSH_PORT:-22}' | wc -l` 下降且新连接能完成认证。

### 跳板不要求搬密钥

目标机往往已经授权了同一把机群公钥。先做只读指纹比对（两端各 `ssh-keygen -lf <该文件>`，看 `SHA256:` 字符串是否一致），一致就无需任何密钥搬运；只有缺公钥时才追加。**绝不要求用户把私钥贴出来或拷到别处**——私钥只在它原本所在的那台机器上使用。

### 桌面端（Hermes Desktop）也在用这条链

图形客户端/桌面端 SSH 表单只传别名或 `user@host:port`、不带 `-F` 时，读的就是客户端默认 SSH 配置：`~/.ssh/config` 里的 `Include ~/.ssh/vps.config` + 目标块里的 `ProxyJump` 会自动生效，不需要在表单里额外配置跳板。Windows 客户端若不支持 ControlMaster，复用收益会受限。
