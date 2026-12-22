# ssh-vps-manage

A generic agent skill for managing VPS instances over SSH: fresh-VPS initialization workflow, per-alias SSH access, per-host keys, port switching with rollback protection, host audits, BBR/network tuning, UFW firewall, DNS/IPv6, time/swap, Caddy, and Docker.

## Install

Copy or symlink `skills/ssh-vps-manage` into the skills directory your agent loads, then restart the agent/session so the skill list refreshes (the skill is location-independent; set `SKILL_DIR` to its directory before running commands).

```bash
# Claude Code
mkdir -p ~/.claude/skills && cp -r skills/ssh-vps-manage ~/.claude/skills/

# Hermes Agent
mkdir -p ~/.hermes/skills && cp -r skills/ssh-vps-manage ~/.hermes/skills/
```

- Windows: run the same commands in Git Bash (paths are `~/.claude/skills/` or `~/.hermes/skills/` inside Git Bash).
- Verify the install: the skill shows up in the agent's skill list as `ssh-vps-manage`, or check `ls ~/.claude/skills/ssh-vps-manage/SKILL.md`.
- Symlinking (`ln -sfn "$PWD/skills/ssh-vps-manage" ~/.claude/skills/ssh-vps-manage`) keeps the checkout live; copying is safer if the agent does not follow symlinks.

## Requirements

- Local: `bash`, `ssh`, `ssh-keygen` (OpenSSH), and a working `python3` or `python` (SSH config editing; on Windows use a real Python install, not the app-store stub). `PyYAML` for `scripts/validate-skill.py` (`pip install pyyaml`). `expect` for password-based key deployment (Git Bash does not bundle it; use WSL or append the public key manually). `sshpass` is optional.
- Remote: Debian/Ubuntu Linux with systemd.

## Layout

- `skills/ssh-vps-manage/SKILL.md` — entry point, command reference, safety rules, verification
- `skills/ssh-vps-manage/references/` — topic guides
- `skills/ssh-vps-manage/scripts/` — helper scripts, validator, and offline/Docker tests
- `skills/ssh-vps-manage/evals/triggers.json` — routing trigger queries for tuning the description

## Verification

```bash
SKILL_DIR=/path/to/skills/ssh-vps-manage
pip install pyyaml
python3 "$SKILL_DIR/scripts/validate-skill.py"   # frontmatter, char limits, links, When to Use
bash "$SKILL_DIR/scripts/verify-skill.sh"
bash "$SKILL_DIR/scripts/verify-skill.sh" --docker
```

GitHub Actions runs the validator, `bash -n` syntax check, and offline regression tests on every push and pull request.

No machine-specific hosts, private repositories, product-specific panel bindings, or credentials are included. Defaults are stored under `~/.ssh/vps.config` and `~/.ssh/vps-keys/<alias>`.
