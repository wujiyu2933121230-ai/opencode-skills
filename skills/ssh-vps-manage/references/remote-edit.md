# 远端文件精细编辑（Pull-Patch-Push）与多行脚本执行

修改远端复杂配置文件（Nginx、Xray JSON、Docker Compose、systemd 单元或系统参数）时，**严禁在远端盲目拼接 `sed` 或无校验整文件覆写**，统一采用具备远端自动回滚保护的 Pull-Patch-Push 流程。

## 1. Pull-Patch-Push 三步契约

### Step 1: Pull（拉取至本地 Scratch 暂存区）
```bash
bash ~/.hermes/skills/ssh-vps-manage/scripts/ssh-vps.sh pull <alias> <remote_path> [local_path]
```
- 省略 `local_path` 时默认存入 `${TMPDIR:-/tmp}/hermes-vps-patch/<alias>/<filename>`。
- **原始基线保护**：首次拉取自动生成 `<local_path>.bak`；后续对同一本地路径再次执行 `pull` **不会覆盖已有 `.bak`**，确保最初基线不被冲掉。

### Step 2: Patch（本地精准编辑）
- 使用 Hermes 原生 `read_file` 阅读暂存文件，并用原生 `patch` 工具做局部精确修改（利用本地模糊匹配与语法检查，彻底规避多层 SSH 引号转义破坏缩进或 `$` 变量展开）。

### Step 3: Push & Auto-Rollback（推送校验与失败自动回滚）
```bash
bash ~/.hermes/skills/ssh-vps-manage/scripts/ssh-vps.sh push <alias> <local_path> <remote_path> --check '<verify_cmd>'
```
- 常用 `--check` 示例：
  - Nginx / OpenResty：`--check 'nginx -t'` 或 `--check 'docker exec openresty openresty -t'`
  - Xray：`--check 'xray run -test -config /etc/xray/config.json'`
  - Compose：`--check 'docker compose -f /opt/app/docker-compose.yml config >/dev/null'`
  - SSHD：`--check 'sshd -t'`
- **远端自动回滚机制**：`push` 在上传覆盖前先在远端生成 `<remote_path>.bak.<timestamp>` 备份（若目标原本不存在则标记为新建文件）。一旦 `scp` 中断或 `--check` 返回非零退出码，脚本**立即自动用远端备份恢复原文件**（新建文件则自动删除坏文件）并以非零状态退出，无需依赖本地是否存在 `.bak`，杜绝坏配置留在远端。

## 2. 多行远端脚本执行（`ssh-vps-run.sh`）

凡涉及多行命令、内含单双引号/JSON/`awk`/管道组合的远端操作，避免塞进单行 `ssh '...'` 嵌套引号，统一通过单引号 heredoc 交给 `ssh-vps-run.sh` 在对端以 `bash -s` 执行：

```bash
bash ~/.hermes/skills/ssh-vps-manage/scripts/ssh-vps-run.sh <alias> <<'REMOTE'
set -euo pipefail
uname -a
ss -lntup | head -n 15
REMOTE
```
