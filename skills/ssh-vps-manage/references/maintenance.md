# 批量系统更新与磁盘残留安全清理

## 1. 批量系统更新（防 conffile 交互卡死）

由于 `lock` / `port` 修改过 `/etc/ssh/sshd_config`，直接运行普通 `apt upgrade -y` 在遇到 `openssh-server` 等包更新时会弹出交互式配置保留询问，导致前台命令挂起超时或无人值守任务失败。必须显式传入 `DEBIAN_FRONTEND=noninteractive` 与 `dpkg` 旧配置保留参数。

在同一轮并行对各节点下发 `terminal` 调用（`timeout=300`）：

```bash
ssh -F ~/.ssh/vps.config <alias> \
  "DEBIAN_FRONTEND=noninteractive apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade 2>&1 | tail -5"
```

- **耗时期望**：长期未更新、积压 50+ 包的节点耗时 2–3 分钟属正常解压与触发器耗时。
- **后台等待**：若某节点任务在执行中途转入后台，使用 `process_manage(action='wait', session_id=...)` 等待收割结果，切勿重复下发造成 `dpkg` 锁冲突。
- **例行自动更新策略**：周期性自动更新统一采用 `unattended-upgrades`（默认仅自动安装安全更新并保留本地修改过的配置文件，配置方法见 `references/security-audit.md`），避免在 crontab 中裸跑全量 `apt upgrade`。若节点存在历史 `apt upgrade` cron 条目，迁移至 `unattended-upgrades` 后将其移除。

### apt 全挂先查 dpkg --audit（grub-pc 半配置是高频元凶）

- 任何 `apt install` / `apt upgrade` 都报 `E: Sub-process /usr/bin/dpkg returned an error code (1)` 时，先 `dpkg --audit` 找半配置包，再看 `/var/log/apt/term.log` 里它 postinst 的报错，不要怪网络或盲目重试安装——一个包卡在半配置会拖挂机器上一切 dpkg 操作。
- BIOS VPS 的高频元凶是 grub-pc：debconf 里 `grub-pc/install_devices` 为空 → postinst 的 `grub-install` 失败（日志出现 `You must correct your GRUB install devices`）→ 永久半配置。修法（写引导盘属高危，先向用户说明影响并获批）：`echo 'set grub-pc/install_devices /dev/sda' | debconf-communicate && DEBIAN_FRONTEND=noninteractive dpkg --configure -a`——向机器当前正在引导的同一块盘重写 grub 是幂等操作，grub-install 失败也不动现有 MBR。修完 `dpkg --audit` 输出为空才算干净。

## 2. 磁盘残留排查与安全清理（先留存、再注销、后清理）

### 典型清理项与标准命令
1. **历史安装包与解压目录**：检查 `/root/*-linux-amd64*`、`/root/*.tar.gz`、`/root/*.zip`（例如面板安装后遗留的解压目录常占 180MB+，核实正式运行目录（如 `/opt/<panel>`）正常后删除）。
2. **Docker 虚悬资源与膨胀日志**：
   - 虚悬镜像与匿名卷：`docker image prune -f && docker volume prune -f`。
   - 容器 JSON 日志：`find /var/lib/docker/containers/ -name "*-json.log" -size +20M`。**严禁直接 `rm` 运行中容器的日志文件**（进程文件句柄未释放不会回收磁盘块），必须用 `truncate -s 0 <log_path>` 原地清零。
3. **APT 缓存与冗余旧内核**：
   - 清缓存：`apt-get clean`。
   - 旧内核：运行第三方内核（如 XanMod）的机器常残留多个发行版旧内核（单个 `/lib/modules/*` 约 400MB）。先 `dpkg -l | grep linux-image` 确认至少保留最新一个官方内核作保底，再执行 `DEBIAN_FRONTEND=noninteractive apt-get autoremove --purge -y`。
4. **Systemd 日志与临时文件**：`journalctl --vacuum-time=3d`；排查 `/tmp` 超过 3 天的排障产物及 `/opt` 下已无对应服务/容器的游离目录。
   - **journal 是 fail2ban / sshd 的取证来源，别为几十 MB 删它**：磁盘还有几十 GB 空闲时，把 125M 压到 57M 只省 67M，却会一起吃掉失败登录与爆破记录（`fail2ban-client status` 的 `Total failed`、封禁溯源全依赖它）。要长期压体积用 `journald.conf` 的 `SystemMaxUse=50M` 让它自己滚动，而不是事后 vacuum。动过就在台账写清现行值，别留「vacuum 未执行」这种过期结论。
   - `/var/run/reboot-required` 的判读见 `references/host-health-check.md`：`/run` 是 tmpfs，该文件必是本次 uptime 内写的，`apt list --upgradable` 为 0 不能证明它是过期标记——先比 `uname -r` 与 `/boot/vmlinuz-*` 的最新版本，内核不一致就是真待重启，问用户何时重启，别直接删。

### 数据库备份防误删红线（强制执行）
- 遇到 `.sql`、`.dump`、`.sqlite` 等数据库转储或备份文件，**严禁直接在远端删除**。
- 清理前必须先拉回管控端归档并校验文件非空：
  ```bash
  scp -F ~/.ssh/vps.config <alias>:/path/to/backup.sql ~/backup_<alias>_$(date +%Y%m%d).sql.bak
  test -s ~/backup_<alias>_$(date +%Y%m%d).sql.bak
  ```
- 本地校验完整后，方可在远端移除原文件。

### 备份脚本本身也要验收（不是「文件生成了」就算）

- **只备数据库等于没备**：自建服务（网关、面板、队列）的渠道 key / 凭据常由 `CRYPTO_SECRET` 类 env 加密落库，库里只剩密文。备份集必须同时收 `env`、反代配置、unit 文件（注意发行版自带的 unit 在 `/usr/lib/systemd/system/`，不在 `/etc/systemd/system/`），否则换了机器解不开库里的密文。
- **写完看两样东西，不看「文件存在」**：`systemctl show -p Result --value <backup.service>` 必须是 `success`，`stat -c '%a' <归档>` 必须是 600。`set -e` 的脚本里只要有一条 `tar` 因路径写错非零退出，后面的 `chmod 600` 就不会执行——归档照样生成，但含 secret 的包停在 644，而 `ls` 看起来一切正常。
- **每日带 secret 的归档要真做一次还原演练**：解开包 → 逐项对拍密钥与线上是否一致 → 用备份库跑 `integrity_check` 与关键表计数 → 配置文件过一遍语法检查（如 `caddy validate`），三项都过才能说「可恢复」。

### 彻底停用与注销废弃服务
- **系统级 systemd 服务**：
  ```bash
  systemctl stop <unit> && systemctl disable <unit> && rm -f /etc/systemd/system/<unit> && systemctl daemon-reload && systemctl reset-failed
  ```
- **用户级 systemd 服务**（带 `Restart=always` 自愈守护时）：root 下先声明 `export XDG_RUNTIME_DIR=/run/user/0`，执行 `systemctl --user stop <unit> && systemctl --user disable <unit>`，删除 `~/.config/systemd/user/<unit>` 及 `wants/` 软链，再执行 `systemctl --user daemon-reload && systemctl --user reset-failed`。

## 4. swap 重建与内核清理的收尾验证

- **swapfile 过大是隐形磁盘杀手**：小内存机（≤1G RAM）常见 4.8G 盘上一个 1.9G 的 `/swapfile`、使用量 0，等于白占 40% 磁盘。缩到 1G：
  ```bash
  free -m; swapon --show        # 前置：确认内存压力不大、swap used 为 0
  swapoff /swapfile && rm -f /swapfile
  fallocate -l 1G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
  chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  ```
  fstab 一般按路径挂（`/swapfile swap swap defaults 0 0`），重建后 UUID 变化不影响开机；别忘 `grep swap /etc/fstab` 确认条目在。
- **内核：`autoremove --purge` 挑不出来时要显式点名**。运行第三方内核（XanMod）时，多装的发行版内核不会被判定为冗余，需 `DEBIAN_FRONTEND=noninteractive apt-get purge -y linux-image-<旧版本> linux-headers-<旧版本>`。
- **收尾必查引导项**：`update-grub` 后三样对齐——`grep -c '^menuentry' /boot/grub/grub.cfg`（应为 1）、`ls /usr/lib/modules`、`uname -r`。对不上就是删了正在用的内核，下次重启进不了系统；同时确认 `/boot` 下对应的 `vmlinuz-*` 与 `initrd.img-*` 都在。
- **安装包残留与已装面板要区分**：删 `/root/<panel>-linux-amd64/` 类目录前，先同时确认 `/opt/<panel>`、`command -v <panel-ctl>`、`systemctl list-units --all | grep -i <panel>` 三者都不存在；任何一项在就说明面板在用，只能删 `.tar.gz`。

## 3. 远程交互式一键脚本安装约定
执行第三方一键安装脚本（如面板类安装器）时：
- 不要把确认字符当位置参数传（`bash <(curl ...) y` 常被脚本解析为目标版本号）。
- 不要用单行 `echo "y" | bash <(curl ...)` 管道喂输入（首个提示消费完管道关闭后，后续交互项全部读到 EOF 空值导致配置异常）。
- **正确做法**：不喂额外输入让脚本按默认参数完成安装，随后通过该软件自带的 CLI 子命令显式修改端口、账号与凭据。
