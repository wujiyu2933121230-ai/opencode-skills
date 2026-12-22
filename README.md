# ssh-vps-manage

一个通过 SSH 管理 VPS 的通用 agent skill。装上后可以让 AI 帮你做：

- 新机初始化：接入、专属密钥、关密码登录、改随机端口、防火墙、DNS、时区、Swap、BBR
- 日常运维：巡检、UFW 规则、DNS/IPv6、Caddy 建站/反代、Docker、系统更新、磁盘清理

## 安装

把 `skills/ssh-vps-manage` 整个目录复制到你的 agent 读取 skill 的地方，然后重启 agent 或新开一个会话。

```bash
# Claude Code
mkdir -p ~/.claude/skills && cp -r skills/ssh-vps-manage ~/.claude/skills/

# Hermes Agent
mkdir -p ~/.hermes/skills && cp -r skills/ssh-vps-manage ~/.hermes/skills/
```

- Windows 在 Git Bash 里执行同样的命令。
- 装好后 agent 的技能列表里会出现 `ssh-vps-manage`；也可以看 `ls ~/.claude/skills/ssh-vps-manage/SKILL.md` 在不在。
- 想改仓库后立刻生效，可以把 `cp -r` 换成软链接（`ln -sfn "$PWD/skills/ssh-vps-manage" ~/.claude/skills/ssh-vps-manage`）；不确定就用复制，最稳。

## 需要什么

- 本机：`bash`、`ssh`、`ssh-keygen`（OpenSSH），以及可用的 `python3` 或 `python`（Windows 要装真正的 Python，不能用应用商店的占位版）。
- 校验工具需要 `PyYAML`：`pip install pyyaml`。
- 用初始密码下发公钥需要 `expect`（Git Bash 没有，可用 WSL 或手动把公钥加到目标机）；`sshpass` 可选。
- 远端：Debian / Ubuntu，带 systemd。

## 目录说明

- `skills/ssh-vps-manage/SKILL.md` — 入口：命令速查、安全规则、验证方法
- `skills/ssh-vps-manage/references/` — 各专题文档（初始化、BBR、UFW、DNS、Caddy、Docker 等）
- `skills/ssh-vps-manage/scripts/` — 脚本、校验工具、离线/Docker 测试
- `skills/ssh-vps-manage/evals/triggers.json` — 触发词测试问题，用来调整 description
- `.github/workflows/validate-skill.yml` — 每次推送自动运行的检查

## 怎么验证

```bash
SKILL_DIR=/path/to/skills/ssh-vps-manage
pip install pyyaml
python3 "$SKILL_DIR/scripts/validate-skill.py"   # 检查格式、字符数、引用的文件
bash "$SKILL_DIR/scripts/verify-skill.sh"        # 离线回归测试
bash "$SKILL_DIR/scripts/verify-skill.sh" --docker   # Docker 沙盒完整测试
```

在 GitHub 上每次 push 或提交 PR，都会自动跑格式检查、脚本语法检查和离线回归测试。

默认配置保存在 `~/.ssh/vps.config`，每台机器的独立密钥在 `~/.ssh/vps-keys/<别名>`。仓库里不包含任何真实主机、私有仓库、面板绑定或密码凭据。
