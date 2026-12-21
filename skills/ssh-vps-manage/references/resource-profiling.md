# 主机资源全维画像与时序负载分析（含 1Panel monitor.db）

当用户要求查看机器资源占用并同时给出**默认（当前）、历史平均、最高峰值、最低谷值**时，`top` / `free` / `df` 只能提供瞬时快照，而精简系统往往未启用 `sysstat/sar`。在**已安装 1Panel 的机器**上，直接读取其内置 SQLite 监控库获取高精度时序统计。

## 1. 时序数据源与字段单位

- **数据库路径**：`/opt/1panel/db/monitor.db`（默认每 5 分钟采样一次）。
- **核心表与单位换算**：
  - `monitor_bases`：`cpu`（%）、`memory`（%）、`load_usage`（%）、`cpu_load1` / `cpu_load5` / `cpu_load15`（系统负载）、`top_cpu` / `top_mem`（JSON 字符串，记录采样时刻占用最高的进程详情）。
  - `monitor_ios`：`name`（如 `vda` 或 `all`）、`read` / `write`（**原始单位 Bytes/s**，除以 `1024` 换算为 KB/s）。
  - `monitor_networks`：`name`（如 `eth0` 或 `all`）、`up` / `down`（**单位 KB/s**）。

## 2. 统计口径与执行方式

- **默认（当前）**：取各时序表 `ORDER BY id DESC LIMIT 1` 最新一条记录，并可结合实时 `free -h`、`df -h /` 交叉核对。
- **平均 / 最高 / 最低**：分别聚合 `AVG(col)`、`MAX(col)`（附带峰值 `created_at` 时间戳及当时的 `top_cpu` / `top_mem` 定位诱因）、`MIN(col)`。
- **调用现成聚合脚本**：
  - 本机已装 1Panel 时直接执行：
    ```bash
    python3 ~/.hermes/skills/ssh-vps-manage/scripts/probe-resource-stats.py
    ```
  - 远端已装 1Panel 的节点通过 `ssh-vps-run.sh` 投递给 `python3 -` 执行（零落地文件）：
    ```bash
    bash ~/.hermes/skills/ssh-vps-manage/scripts/ssh-vps.sh connect <alias> python3 - \
      < ~/.hermes/skills/ssh-vps-manage/scripts/probe-resource-stats.py
    ```
  - 若目标机器未安装 1Panel，脚本自动提示无历史时序库，退回 `uptime` / `free -h` / `df -h` / `ps` 实时快照采集。

## 3. 迁移目标机资质核验（用数据判断稳定性，别按规格或口碑）

把服务迁进一台机器前，用三组硬数据核验目标机；「低价小规格机不稳定」这类直觉判断可能被数据推翻，反之亦然。

- **可用率记录**：受管机都在 stqfdyr 探针覆盖内，hub 库的 `metric` 表按分钟采样，按天聚合算覆盖率，缺口即离线窗口（更早历史受 `setting.retention_days` 限制查不到）：
  ```sql
  select date(ts,'unixepoch','localtime') d, count(*), min(ts), max(ts)
  from metric where node_id=? and ts>=? group by d order by d;
  -- 覆盖率 = count / ((max-min)/60 + 1)，<99% 的天单独点名；同窗口横向对比全舰队分档
  ```
- **OOM 与重启史**：`journalctl -k --no-pager | grep -ciE 'oom|out of memory'` 必须为 0（往小内存机加常驻服务前的硬门槛）；`last reboot -n 6` 看重启密度与间隔——换内核的一次性成对重启不算病，长间隔单次重启比「从不重启」更可信。
- **真实内存占用用 PSS 口径**：多进程服务（postgres、多 worker 应用）各进程 RSS 直接相加会重复计共享页（实测同一 PG 集群 RSS 合计 379MB、PSS 合计仅 104MB）——算「这套服务迁过去要占多少」用 `/proc/<pid>/smaps_rollup` 的 `Pss` 值求和；有 systemd unit 的服务直接读 `systemctl status <svc>` 的 `Memory:`（cgroup 口径）最省事。

## 4. 小内存机落位预算：某服务能不能塞进这台

用户问「X 放到 Y 上有没有压力 / 重装后能精简什么」时，先实测再算账，不按规格或口碑拍。

- **服务真实占用**：`systemctl show <svc> -p MemoryCurrent -p MemoryPeak -p CPUUsageNSec -p ActiveEnterTimestamp` + `ps -o rss=,%cpu=,etime=,time= -p <pid>`。`MemoryCurrent` 含 page cache——读 `/sys/fs/cgroup/system.slice/<svc>.service/memory.stat` 的 `anon` 与 `file` 分列（例：cgroup 402MB = anon 207MB + file 167MB）；报常驻用 RSS/anon。平均 CPU = 累计 `time` ÷ `etime`（例：25 天累计 6h41m ≈ 1.1% 单核）。
- **依赖必须查配置，不按印象**：读应用自己的配置（读应用配置确认其实际使用的数据库类型，不要假设 SQLite 存在）；数 `information_schema.tables` 表数、库体积、`pg_stat_activity` 连接数。目标机没装该依赖 → 必须把加装成本算进预算（PG 常驻 80–150MB，shared_buffers 调到 64M 可再压）。
- **目标机现状**：`free -m` 看 **available**（不是 free）、`swapon --show`、`ps -eo pid,comm,rss,%cpu --sort=-rss | head`、`systemctl show <每个 unit> -p MemoryCurrent`。
- **判读**：available −（服务 RSS + 依赖）后剩 ≥ ~30% 才算有余量；剩 15–25% 且 1 核 → 明说「装得下但紧」，风险点是峰值任务（测速/批量操作）触发 swap；控制面服务别和它管理的节点放同一台小机（机器挂 = 节点、面板、监控全挂）——要提这一点，但用户已拍板长期主力机时给精简+调参方案，不硬拦。
- **小机可精简项**：journald 设 `SystemMaxUse=30M`（未限时可达 ~99MB 磁盘 / ~85MB 内存）、可退役的可选组件（如可选监控 agent ≈ 20MB）、旧脚本/备份/历史日志/占位站；不能动的：节点 agent（自建 agent ~115MB cgroup）、guard agent、防火墙/SSH、反代（Caddy）、必需数据库。
