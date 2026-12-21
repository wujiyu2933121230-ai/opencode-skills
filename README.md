# ssh-vps-manage

A generic Hermes skill for managing VPS instances over SSH: per-alias SSH access, per-host keys, port switching with rollback protection, host audits, BBR/network tuning, UFW firewall, DNS/IPv6, time/swap, Debian/Ubuntu reinstall notes, Caddy, and Docker.

## Install

Copy `skills/ssh-vps-manage` into your Hermes skills directory (for example `~/.hermes/skills/ssh-vps-manage`), or use the skill registry workflow supported by your Hermes installation.

## Layout

- `skills/ssh-vps-manage/SKILL.md` — entry point, command reference, safety rules, verification
- `skills/ssh-vps-manage/references/` — topic guides
- `skills/ssh-vps-manage/scripts/` — helper scripts and offline/Docker tests

## Verification

```bash
bash skills/ssh-vps-manage/scripts/verify-skill.sh
bash skills/ssh-vps-manage/scripts/verify-skill.sh --docker
```

No machine-specific hosts, private repositories, or credentials are included. Defaults are stored under `~/.ssh/vps.config` and `~/.ssh/vps-keys/<alias>`.
