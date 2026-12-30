---
name: host-security-check
description: Audit the security of a Linux machine and explain what to fix - exposed ports, firewall, remote access and tunnels, SSH, accounts, persistence, suspicious processes, containers, secret files, SUID, updates, and changes since the last scan. Use when the user asks to check whether their computer or server is safe, hacked, remotely accessed or exposed, also in Vietnamese ("kiểm tra bảo mật máy", "máy có bị truy cập từ xa không", "quét an toàn hệ thống"). Not for reviewing source code.
---

# Host security check

Audit the machine the user owns or administers, then explain the result in their language.

## Run

```bash
bash <skill-dir>/scripts/audit.sh --state ~/.local/state/host-security-check/$(date +%F-%H%M).state
```

- Create the state directory first: `mkdir -p -m 700 ~/.local/state/host-security-check`.
- If an older snapshot exists there, add `--compare <newest older file>`. New ports, keys, startup files and SUID files are the most useful lead on a compromise.
- Compare snapshots taken the same way: a `sudo` run sees more than a normal one, so mixing them shows false changes.
- The script changes nothing and sends nothing. It can take a minute (it walks the file system for SUID files).
- Do not run `sudo` yourself. Say which checks were skipped and give the user the command to run: `sudo bash <skill-dir>/scripts/audit.sh`.
- Debian and Ubuntu are the main target. On other distributions some checks report `SKIP`.

## Read the result

A finding is a lead, not a verdict. Before reporting a HIGH or MED, check it against this machine:

| Finding | Check |
|---|---|
| Exposed port | `docker ps` and `ss -tulpn` for the owner. A LAN address is reachable by the local network; internet exposure also depends on the router or cloud firewall. |
| Container publishes on all interfaces | Fix is `127.0.0.1:HOST:CONTAINER` in compose or `-p`, then recreate. ufw does not block it. |
| Remote access process | Ask whether the user installed it. |
| Unowned SUID file | Check path, owner, date. Some vendor installers create these legitimately. |
| Deleted or memory-backed executable | Normal after upgrades and in browsers; worry only if the path is unfamiliar. |
| Unknown key, cron line or startup file | Show it and ask. Do not remove it. |

See [references/remediation.md](references/remediation.md) for fixes.

## Report

1. One line answering the question asked (for example: no sign of remote access, two things to fix).
2. Fix now: each real HIGH/MED with its consequence and the exact fix.
3. Worth knowing: LOW items, briefly.
4. Looked clean.
5. Not checked: every skipped check. A clean result without root is not proof the machine is clean, and a scan from inside a compromised machine can be fooled.

## Rules

- Report only; change nothing until the user agrees to a named change.
- Never print secret values, private keys or `.env` contents.
- Testing whether a service accepts a default or empty password is a separate step: ask first, and only for services on the user's own machine.
- The output lists ports, users and paths. Keep it off public repos, issues and pastebins.
- If something looks like an active intrusion, say so first and suggest disconnecting the network and keeping evidence before cleaning.
