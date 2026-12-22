# BBR 网络调优（SSH 执行版）

用户不需要自己执行任何命令。用户说「给某台 VPS 开 BBR / 检查一下 BBR / 把 BBR 还原」时，由 agent 通过 SSH 在目标机上执行本 skill 的 `scripts/bbr-tune.sh`，回报前后状态与验证结果。

## When to Use

- 用户要求给某台 / 多台 VPS 开启 BBR 或调整内核网络参数
- 用户问「这台 BBR 生效了吗」「要不要开」「怎么还原」
- 需要回滚已写入的 BBR 配置

不适用：DNS 设置、IPv6 开关（走本 skill 对应的 DNS/IPv6 参考文档）。内核固定用发行版默认（Debian 13 自带 BBR），不换内核、不上 BBRv3。

## 执行方式（通过 SSH）

先按本 skill 接入机群（`~/.ssh/vps.config` 别名、root；新机用每机独立密钥 `~/.ssh/vps-keys/<alias>`，端口见该别名 `Port`）；不要猜别名，`~/.ssh/vps.config` 的 `Host` 要用全称。配套脚本：本 skill 的 `scripts/bbr-tune.sh`。

单机流程：

```bash
SKILL_DIR=/path/to/ssh-vps-manage   # 改成实际安装目录（脚本在 scripts/）
VPS_SH="$SKILL_DIR/scripts/ssh-vps.sh"

# 1) 上传脚本到目标机（push 内建远端备份/校验）
bash "$VPS_SH" push <alias> "$SKILL_DIR/scripts/bbr-tune.sh" /usr/local/sbin/bbr-tune.sh \
  --check 'test -f /usr/local/sbin/bbr-tune.sh'

# 2) 先只读查看（不改任何东西）
bash "$VPS_SH" connect <alias> 'bash /usr/local/sbin/bbr-tune.sh status'

# 3) 用户确认要开之后才 apply
bash "$VPS_SH" connect <alias> 'bash /usr/local/sbin/bbr-tune.sh apply'

# 4) 逐项回读验证
bash "$VPS_SH" connect <alias> 'bash /usr/local/sbin/bbr-tune.sh check'

# 需要还原时
bash "$VPS_SH" connect <alias> 'bash /usr/local/sbin/bbr-tune.sh revert'
```

- 多台机器可以并行发多个工具调用，但**不要**用 `&` 后台；每台单独拿结果。
- 先 status 给用户看现状，再 apply；不要让用户自己跑脚本或粘贴命令。
- 不要直接 `ssh` 绕过本 skill 的既有约定；端口/密钥/别名以本 skill 为准。

## 脚本做的事

1. 写 `/etc/sysctl.d/zzz-vps-net.conf`（排在已有 `99-*` / `zzz-local.conf` 后面）：

```ini
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0
```

2. 首次 apply 先把原 sysctl 配置、`/etc/sysctl.conf` 实际文件、各键原运行时值快照到 `/root/vps-bbr-backup/`；
3. 注释掉 `/etc/sysctl.conf`（最后加载）里同名键，防止盖掉 `zzz-*`；
4. `sysctl -p` 后逐键回读；任何一项不符就自动回滚并返回非 0；
5. 对容器等缺少 `net.core.default_qdisc` 的环境跳过该键并提示，不中断其它键；
6. 最后报告默认出口网卡的**实际** qdisc，但不自动 `tc qdisc replace`。

## 必须知道的限制（回报时要讲）

- `net.core.default_qdisc = fq` **只对之后新建的网卡生效**；正在用的 eth0 往往还是 `fq_codel`，重启后才是 `fq`。Linux 4.20+ 的 BBR 自带 TCP pacing，不强制 fq 也能工作，但 fq 仍是最推荐的搭配。
- **不要**为了立刻切 fq 去 `tc qdisc replace dev eth0 root fq`：机器上若已有 HTB/CAKE 限速会被直接顶掉。
- BBR 只作用于**本机作为发送方**的连接；做代理时主要是 VPS → 客户端方向受益，客户端上传由客户端自己决定。
- BBR 在**高延迟、有随机丢包**的跨洋链路上提升明显；低延迟、低丢包链路上收益很小。和 CUBIC 流共享瓶颈时可能多占带宽。
- 其余项多为边际/条件生效：`tcp_fastopen=3` 需要程序支持，`tcp_mtu_probing=1` 只在 PMTU 黑洞时有用，`somaxconn/backlog` 只在并发建连高时有用。真正的主收益是 BBR + fq + 缓冲上限。
- 16 MB 是**上限**不预分配；约够 200ms RTT 下 670 Mbps 单流、100ms 下 1.3 Gbps。

## 验证（回报必须包含）

```bash
# 脚本自带（返回 0 = 全部期望值匹配）
bash /usr/local/sbin/bbr-tune.sh check

# 用新增的 TCP 连接确认真的用 bbr
ss -ti | grep -m3 bbr

# 看网卡实际队列
tc qdisc show dev $(ip route show default | awk '{for(i=1;i<=NF;i++)if($i=="dev"){print $(i+1);exit}}')
```

- `status`/`check` 里出现 `MISMATCH` 就是没生效：先看 `/etc/sysctl.conf` 是否还有同名键、`/etc/sysctl.d` 是否有排序更后的文件。
- 想看真实收益，用 `nstat -az | grep -E 'TcpOutSegs|TcpRetransSegs'` 与前后 iperf3/实际下载对比；不要凭设置成功就宣称提速。

## 脚本维护与测试

- 脚本支持 `BBR_CONF` / `SYSCTL_CONF` / `BBR_BACKUP_DIR` 环境变量覆盖路径，便于临时目录测试。
- 改动用 Debian 12 容器验证：`docker run --rm --privileged -v <script>:/bbr-tune.sh:ro debian:12 bash /t.sh`；容器 `/proc/sys` 缺 `net.core.default_qdisc`，脚本会跳过缺失键、其余键仍可 apply/check/revert（容器 netns 内改动，不影响宿主）。
- apply 顺序必须是先写配置、再注释 `/etc/sysctl.conf` 同名键；写配置失败也要 `restore_snapshot` 并删 `snapshot.ok`，否则 `/etc/sysctl.conf` 会停在被注释状态。
- 改完先 `bash -n` + `shellcheck -x` 再跑容器测试。

## 配套：initcwnd 32（独立脚本）

- `bbr-tune.sh` 只管 sysctl，不动路由。初始化默认还会装 `scripts/initcwnd-tune.sh`（`apply` / `check` / `revert`）：把 v4/v6 默认路由设为 `initcwnd 32 initrwnd 32` 并装 `initcwnd-tune.service` 开机重放；只对新建连接起步有效，见 `references/vps-initialization.md` 10b。
- 两者互不依赖，可单独启停；initcwnd 不影响 qdisc/htb。

## 失败与回滚

- `apply` 返回非 0：脚本已经尝试回滚；再跑 `status` 确认，不要连续重试 apply。
- `revert` 会恢复本次 apply 前的配置文件和**当时的运行时值**，之后 `status` 应回到原值。
- 手工兜底：删除 `/etc/sysctl.d/zzz-vps-net.conf`，恢复 `/root/vps-bbr-backup/conf.bak`（原来没有该文件则不存在），再按 `/root/vps-bbr-backup/prev.txt` 逐键 `sysctl -w`。
- 不换内核、不上 BBRv3：内核固定用发行版默认（Debian 13 自带 BBR）。
