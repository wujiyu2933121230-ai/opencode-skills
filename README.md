# ssh-vps-manage

A generic agent skill for managing VPS instances over SSH: per-alias SSH access, per-host keys, port switching with rollback protection, host audits, BBR/network tuning, UFW firewall, DNS/IPv6, time/swap, Debian/Ubuntu reinstall notes, Caddy, and Docker.

## Install

Copy `skills/ssh-vps-manage` into any skills directory your agent uses (the skill is location-independent; set `SKILL_DIR` to its directory before running commands).

## Layout

- `skills/ssh-vps-manage/SKILL.md` — entry point, command reference, safety rules, verification
- `skills/ssh-vps-manage/references/` — topic guides
- `skills/ssh-vps-manage/scripts/` — helper scripts and offline/Docker tests

## Verification

```bash
SKILL_DIR=/path/to/skills/ssh-vps-manage
bash "$SKILL_DIR/scripts/verify-skill.sh"
bash "$SKILL_DIR/scripts/verify-skill.sh" --docker
```

No machine-specific hosts, private repositories, product-specific panel bindings, or credentials are included. Defaults are stored under `~/.ssh/vps.config` and `~/.ssh/vps-keys/<alias>`.
