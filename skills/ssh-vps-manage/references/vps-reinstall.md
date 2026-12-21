# VPS 重装 Debian 13（通用安全流程）

毁灭性操作：**清空整块系统盘、不可恢复**。仅在用户明确要求重装/清盘重装时，由 Hermes 通过本 skill 的 SSH 通道执行。可使用云厂商控制台提供的 Debian 13 镜像/救援重装，或自行审计并校验过哈希的 Debian 13 网络重装脚本。

**重装前约定**
- **端口不固定**：重装前先把目标机切到随机高端口（20000–32767，`port <alias>`），重装沿用该端口；
- **每机独立新密钥**：使用 `~/.ssh/vps-keys/<alias>` 专属 ed25519 密钥，不迁移旧的全机共享公钥；避免一把密钥泄露影响所有机器。

## When to Use

- 用户明确说「重装 / 清盘 / DD 成 Debian 13」
- 回到干净系统后重新按需要接入服务

不适用：只想换反代/卸面板（那是 Caddy 迁移，可回滚）；容器环境（OpenVZ/LXC/Docker）直接拒绝；仅 KVM / VMware / Hyper-V / 独立服务器可用。

## 红线（每一道不可省）

1. **明确确认**：动手前先向用户确认：目标别名、清空整块系统盘、现有服务/脚本会全部消失、重装后使用新的随机高端口与本机专属新密钥、装完要不要恢复服务；并提醒「确认商家控制台/VNC 可以进，网络起不来只能靠面板救」。
2. **先备份**：在目标机打包关键配置并拉回本地（不要打印内容）：
   - `/etc/ssh/sshd_config` 及 `sshd_config.d/`、`/etc/network/interfaces`、`/etc/systemd/system/`、`/etc/fail2ban`、`/etc/iptables`（如有）、`/usr/local/bin` 与 `/usr/local/sbin` 下自建脚本、`/root` 下自建脚本、crontab、`dpkg --get-selections`
   - 应用配置目录（如 `/etc/<app>`、`/opt/<app>`）按需打包；存本地 `~/.hermes/cache/scratch/<alias>-predd-<date>/`，校验 tar 可读且体积合理。
3. **准备该机专属新密钥（不复用共享密钥）**：
   - 若 `~/.ssh/vps-keys/<alias>` 不存在，本机生成 ed25519 专用密钥（加入注释方便辨认）：
     ```bash
     mkdir -p ~/.ssh/vps-keys && chmod 700 ~/.ssh/vps-keys
     ssh-keygen -t ed25519 -f ~/.ssh/vps-keys/<alias> -N "" -C "vps-<alias>-$(date +%Y%m%d)"
     chmod 600 ~/.ssh/vps-keys/<alias>
     ```
   - 用当前还能登录的密钥，把新公钥（无 options）追加到远端 `~/.ssh/authorized_keys`（远端原文件先备份）；
   - 验证新密钥可无复用登录：`ssh -F ~/.ssh/vps.config -i ~/.ssh/vps-keys/<alias> -o ControlMaster=no -o ControlPath=none -o IdentitiesOnly=yes -o BatchMode=yes -p <当前端口> root@<IP> 'echo new-key-ok'`；
   - 验证通过后，把旧共享公钥从远端 `authorized_keys` 移除（保留备份），**确保重装准备时 `authorized_keys` 里只剩这把新密钥**（重装脚本通常会把现有授权公钥带入新系统）。
4. **换随机高端口**：
   - 先确认云厂商安全组允许新端口（或暂用面板放行），执行 `bash "$VPS_SH" port <alias>`（省略端口会自动随机生成并写回 `vps.config`、同步防火墙；旧端口在新端口验证后关闭）；
   - 如果商家有 NAT 映射/只认旧端口，按本 skill 的规则处理，不要强改；
   - 确认 `vps.config` 里该别名 `Port` 已是新端口，且 `sshd -T` 生效端口 = 新端口，旧端口已关闭。
5. **检查虚拟化与磁盘**：
   ```bash
   systemd-detect-virt          # 应输出 kvm / vmware / hyper-v / none(裸机)
   lsblk                        # 确认整机系统盘，不误碰数据盘
   findmnt -n -o SOURCE /
   ```
   出现 `lxc`/`openvz`/`docker`/`containerd` 等容器环境立即停止。
6. **准备重装工具并校验**：
   - 优先使用云厂商控制台自带的 Debian 13 重装/镜像；若用脚本重装，固定到明确版本/提交，**逐文件校验 SHA256**，拒绝直接 `curl | sh`；
   - 把审计过的重装脚本（及校验和）上传到目标机 `/usr/local/bin/` 并 `chmod +x`；本地与远端 `sha256sum` 对拍一致；
   - 按该工具文档执行「仅准备引导、不自动重启」步骤，把完整输出记录到 `/root/pre-dd-run.log`；常见网络重装脚本会下载内核与 initrd 到 `/boot` 或 `/reinstall-*`、写 grub `custom.cfg` 并设置 `next_entry`。任何一步报错：**停止，不要重启**，把日志末尾报给用户。

## 重启前核验（全过才能继续）

- 重装脚本下载的内核/initrd 文件存在且非空（按工具默认路径检查，例如 `/reinstall-vmlinuz`、`/reinstall-initrd`）；
- grub 自定义入口或 `grubenv` 已设置一次性启动项（如 `next_entry=...`），且等待重启；
- `/root/pre-dd-run.log` 显示目标系统为 Debian 13、SSH 端口为新的随机端口、携带的公钥只有 `<alias>` 的新专属公钥；
- 再次得到用户确认后才触发重启（SSH 会立刻断开）：
  ```bash
  (nohup sh -c 'sleep 3; systemctl reboot' >/dev/null 2>&1 &)
  ```

## 安装期怎么判断（别把安装环境当新系统）

- 重启后约 1 分钟，安装环境（initrd）可能用重装前设定的同一新端口和同一把新公钥起 SSH——那不是新系统。
- 识别旧环境：`/etc/os-release` 为空/无 `VERSION_ID`；根目录出现 `trans.sh`、`initrd-network.sh` 等安装脚本；`uname -r` 是安装内核。
- 安装期间 SSH 可能「端口通但无响应/超时」数分钟，属正常，不要当故障反复重试。
- 建议使用独立 known_hosts 文件连接，避免污染正式记录：
  ```bash
  ssh -F ~/.ssh/vps.config -i ~/.ssh/vps-keys/<alias> -o UserKnownHostsFile=/tmp/reinstall-known_hosts -o StrictHostKeyChecking=accept-new ...
  ```
- 新系统上线信号：主机键变化（报 `REMOTE HOST IDENTIFICATION HAS CHANGED`），删除旧条目后重连；`grep ^VERSION_ID= /etc/os-release` 为 `"13"` 且 uptime 很小。
- 1C2G / 1Gbps 机器实测：重启到新系统可连约 10 分钟（其中数分钟无响应）。
- 如果一直起不来：常见原因是网卡名变化（如 eth0→ens3）导致网络不通；用商家面板 VNC 检查 `/etc/network/interfaces`，不要反复重跑重装。

## 重装后验收与收尾

1. 更新本地 known_hosts：先备份，再删旧条目并加入新主机键；用本 skill 的别名/每机密钥直连复验（`bash "$VPS_SH" status <alias>` 应为 online，且使用 `~/.ssh/vps-keys/<alias>`）。
2. 系统核验：
   ```bash
   grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release   # Debian 13 / "13"
   sshd -T | grep -E '^(port|passwordauthentication|permitrootlogin|pubkeyauthentication|kbdinteractiveauthentication) '
   # 期望：port <新随机端口> / no / without-password / yes / no
   passwd -S root
   ip -4 addr show scope global; ip route show default
   systemctl --failed --no-legend
   ```
3. 新系统是干净的：原服务、脚本、面板组件都不在了；按用户选择重新部署服务，不要照抄旧机网卡配置。
4. 报结果：Debian 13 版本/内核、IP、新随机 SSH 端口、仅密钥登录结果、待恢复项。

## 失败与回滚

- 准备阶段失败：不要重启；先看 `/root/pre-dd-run.log` 与重装脚本输出；按工具说明取消一次性引导项（如重置 grub `custom.cfg` / `grubenv`）。
- 准备阶段失败时如果已经移除了旧共享公钥，确认新专属公钥仍能登录；必要时恢复 `authorized_keys` 备份。
- 一旦重启进入安装，**不可回滚**；起不来只能商家面板 VNC / 控制台重装。
- 绝不在容器、数据盘不明、或没有本地备份时执行。
