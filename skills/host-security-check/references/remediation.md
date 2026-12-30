# Fixes

Each needs the user's agreement. Note how to undo it before running it.

| Problem | Fix | Watch out |
|---|---|---|
| Docker port on all interfaces | Publish as `127.0.0.1:HOST:CONTAINER`, then `docker compose up -d` | Recreates the container; data must be in a volume |
| Service listening on 0.0.0.0 | Set its bind address to `127.0.0.1` and restart it | Other machines lose access |
| ufw disabled | `sudo ufw default deny incoming && sudo ufw enable` | On a remote server run `sudo ufw allow OpenSSH` first |
| SSH password or root login | `PasswordAuthentication no`, `PermitRootLogin no` in `/etc/ssh/sshd_config.d/00-hardening.conf`, then `sudo sshd -t && sudo systemctl reload ssh` | Confirm key login works first and keep the current session open |
| Key without passphrase | `ssh-keygen -p -f <key>` | Automation using the key will prompt |
| Loose file mode | `chmod 600 <file>` | |
| Plain-text git credentials | `gh auth login`, or a keyring credential helper; then revoke the old token | Deleting the file alone does not revoke it |
| Pending updates | `sudo apt update && sudo apt upgrade` | May need a reboot |
| Root-equivalent group | `sudo gpasswd -d <user> docker` | Docker then needs sudo or rootless mode |
| Unknown SSH key | Remove its line from `authorized_keys` | Keep a copy as evidence |
