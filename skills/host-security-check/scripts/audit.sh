#!/usr/bin/env bash
# Read-only security audit for a Linux host (Debian/Ubuntu first).
# Changes nothing, sends nothing over the network, never prints secret values.
#
#   bash audit.sh                        report on stdout
#   bash audit.sh --state new.state      also save a snapshot
#   bash audit.sh --compare old.state    also show what changed since a snapshot
#   sudo bash audit.sh                   adds the root-only checks
set -u
export LC_ALL=C
umask 077

STATE_OUT="" COMPARE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --state)   STATE_OUT="${2:?--state needs a file}"; shift 2 ;;
    --compare) COMPARE="${2:?--compare needs a file}"; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[ -z "$COMPARE" ] || [ -r "$COMPARE" ] || { echo "cannot read $COMPARE" >&2; exit 2; }

WORK=$(mktemp -d) || exit 1
trap 'rm -rf "$WORK"' EXIT
: >"$WORK/findings"; : >"$WORK/state"; : >"$WORK/skipped"

IS_ROOT=0; [ "$(id -u)" -eq 0 ] && IS_ROOT=1
# Under sudo, "the user" is still the person who ran it.
TARGET_USER="${SUDO_USER:-$(id -un)}"
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)

has()     { command -v "$1" >/dev/null 2>&1; }
section() { printf '\n## %s\n' "$1"; }
finding() { printf '%s\t%s\n' "$1" "$2" >>"$WORK/findings"; printf '  [%s] %s\n' "$1" "$2"; }
skip()    { printf '%s\n' "$1" >>"$WORK/skipped"; printf '  [SKIP] %s\n' "$1"; }
fact()    { printf '%s\t%s\n' "$1" "$2" >>"$WORK/state"; }
indent()  { sed 's/^/  /'; }
redact()  {
  sed -E \
    -e 's/((token|secret|passw(or)?d|api[-_]?key|authkey|auth)[=: ]+)[^ ]+/\1<redacted>/Ig' \
    -e 's#(://[^/:@ ]+:)[^@ ]+@#\1<redacted>@#g'
}

printf '# Host security audit\n'
printf 'time: %s\nhost: %s\nuser: %s\nroot checks: %s\n' \
  "$(date -Is)" "$(uname -n)" "$TARGET_USER" "$([ $IS_ROOT = 1 ] && echo yes || echo no)"

section "1. System and updates"
# shellcheck disable=SC1091
( . /etc/os-release 2>/dev/null; echo "  os: ${PRETTY_NAME:-unknown}" )
echo "  kernel: $(uname -r)"
[ -f /var/run/reboot-required ] && finding MED "reboot required to finish installed updates"
if has apt-get; then
  # Simulation from the local package cache: no download, no change.
  sec=$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep -c '^Inst.*[Ss]ecurity')
  echo "  pending security updates (per local apt cache): $sec"
  [ "$sec" -gt 0 ] && finding MED "$sec security updates pending"
  grep -qs 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/* || finding LOW "automatic security updates are not enabled"
else
  skip "update check (apt not found)"
fi

section "2. Listening ports reachable from other machines"
if has ss; then
  ss -H -tulpn 2>/dev/null | awk '{
      addr=$5; if (addr ~ /^(127\.|\[::1\]|224\.|239\.|\[ff)/) next
      proc="(owner hidden without root)"
      if (match($0, /\(\("[^"]+"/)) proc=substr($0, RSTART+3, RLENGTH-4)
      print $1 "\t" addr "\t" proc }' | sort -u >"$WORK/ports"
  indent <"$WORK/ports"
  # Random high UDP ports churn on every run, so only TCP and low UDP enter the snapshot.
  while IFS=$'\t' read -r proto addr proc; do
    port=${addr##*:}
    { [ "$proto" = tcp ] || [ "$port" -lt 32768 ]; } 2>/dev/null && fact port "$proto $addr $proc"
  done <"$WORK/ports"
  n=$(awk -F'\t' '$1=="tcp"{sub(/.*:/,"",$2); print $2}' "$WORK/ports" | sort -u | grep -c .)
  [ "$n" -gt 0 ] && finding MED "$n TCP port(s) listen on non-loopback addresses"
  for p in 21:FTP 23:Telnet 445:SMB 2375:Docker-API 3306:MySQL 3389:RDP 5432:Postgres 5900:VNC 6379:Redis 9200:Elasticsearch 11211:Memcached 27017:MongoDB; do
    awk -F'\t' -v p="${p%%:*}" '$1=="tcp" && $2 ~ (":" p "$"){f=1} END{exit !f}' "$WORK/ports" \
      && finding HIGH "${p#*:} default port ${p%%:*} is exposed beyond loopback"
  done
else
  skip "port check (ss not found)"
fi

section "3. Firewall and kernel network settings"
if [ -r /etc/ufw/ufw.conf ]; then
  if grep -qi '^ENABLED=yes' /etc/ufw/ufw.conf; then echo "  ufw: enabled"; else finding MED "ufw is installed but disabled"; fi
  [ $IS_ROOT = 1 ] && ufw status verbose 2>/dev/null | indent
elif has firewall-cmd; then
  echo "  firewalld: $(firewall-cmd --state 2>&1)"
elif [ $IS_ROOT = 1 ] && has nft; then
  [ -n "$(nft list ruleset 2>/dev/null)" ] || finding MED "no firewall rules loaded"
else
  skip "firewall rules (need root)"
fi
for kv in net.ipv4.ip_forward:0 net.ipv4.conf.all.accept_redirects:0 net.ipv4.tcp_syncookies:1 \
          kernel.randomize_va_space:2 kernel.yama.ptrace_scope:1 fs.suid_dumpable:0; do
  key=${kv%:*}; want=${kv#*:}
  val=$(cat "/proc/sys/${key//.//}" 2>/dev/null) || continue
  echo "  $key = $val"
  case "$key" in
    net.ipv4.ip_forward) [ "$val" != "$want" ] && finding INFO "IP forwarding is on (normal with Docker or VPNs)" ;;
    kernel.yama.ptrace_scope) [ "$val" -lt "$want" ] && finding LOW "$key=$val lets processes inspect each other" ;;
    fs.suid_dumpable) [ "$val" = 1 ] && finding LOW "$key=1 allows core dumps of privileged programs" ;;
    *) [ "$val" != "$want" ] && finding LOW "$key=$val (usual hardened value: $want)" ;;
  esac
done

section "4. Remote access and tunnels"
RA='sshd|ngrok|cloudflared|frpc|frps|chisel|socat|ncat|tailscaled|zerotier|openvpn|anydesk|teamviewer|rustdesk|xrdp|x11vnc|vncserver|Xvnc|tmate|gotty|ttyd|gnome-remote-desktop|sunshine'
# Match the program name, not the whole command line, so editors and greps do not match.
ps -eo pid=,user=,comm=,args= | awk -v re="^($RA)" '$3 ~ re' | redact >"$WORK/remote"
ps -eo pid=,user=,comm=,args= | awk '$3=="ssh" && / -[A-Za-z]*[RLD]( |[0-9])/' | redact >>"$WORK/remote"
if [ -s "$WORK/remote" ]; then
  cut -c1-200 "$WORK/remote" | indent
  finding MED "remote access or tunnel processes are running; confirm each is yours"
  awk '{print $3}' "$WORK/remote" | sort -u | while read -r c; do fact remote "$c"; done
else
  echo "  none of the known tools is running"
fi

section "5. SSH server, keys and private key protection"
if [ -f /etc/ssh/sshd_config ]; then
  if [ $IS_ROOT = 1 ] && has sshd; then cfg=$(sshd -T 2>/dev/null)
  else cfg=$(cat /etc/ssh/sshd_config.d/*.conf /etc/ssh/sshd_config 2>/dev/null); fi
  printf '%s\n' "$cfg" | grep -Ei '^(port|permitrootlogin|passwordauthentication|permitemptypasswords|allowtcpforwarding|gatewayports|permittunnel) ' | indent
  printf '%s\n' "$cfg" | grep -qiE '^permitrootlogin +yes'       && finding HIGH "sshd allows root login with a password"
  printf '%s\n' "$cfg" | grep -qiE '^permitemptypasswords +yes'  && finding HIGH "sshd allows empty passwords"
  printf '%s\n' "$cfg" | grep -qiE '^passwordauthentication +yes' && finding MED "sshd allows password authentication"
else
  echo "  no SSH server config"
fi
getent passwd | awk -F: '$7 !~ /(nologin|false|sync)$/ {print $6}' | sort -u | while read -r h; do
  for f in "$h/.ssh/authorized_keys" "$h/.ssh/authorized_keys2"; do
    [ -r "$f" ] || continue
    echo "  $f:"
    ssh-keygen -lf "$f" 2>/dev/null | indent | indent
    ssh-keygen -lf "$f" 2>/dev/null | while read -r _ fp _; do fact sshkey "$f $fp"; done
    finding INFO "$f grants login; confirm every key in it"
  done
done
for f in "$TARGET_HOME"/.ssh/*; do
  [ -f "$f" ] && head -n1 "$f" 2>/dev/null | grep -q 'PRIVATE KEY' || continue
  mode=$(stat -c %a "$f")
  case "$mode" in 600|400) ;; *) finding HIGH "private key $f has mode $mode (should be 600)" ;; esac
  # Succeeds only when the key opens with an empty passphrase; output is discarded.
  SSH_ASKPASS=/bin/false ssh-keygen -y -P '' -f "$f" >/dev/null 2>&1 </dev/null \
    && finding MED "private key $f has no passphrase"
done

section "6. Accounts and privileges"
awk -F: '$3==0 && $1!="root"{print $1}' /etc/passwd | while read -r u; do finding HIGH "extra UID 0 account: $u"; done
getent passwd | awk -F: '$7 !~ /(nologin|false|sync)$/ {print $1}' | while read -r u; do echo "  login shell: $u"; fact account "$u"; done
for g in sudo wheel docker lxd disk; do
  m=$(getent group "$g" | cut -d: -f4)
  [ -n "$m" ] || continue
  echo "  group $g: $m"; fact group "$g $m"
  case "$g" in docker|lxd|disk) finding MED "group $g is root-equivalent: $m" ;; esac
done
if [ $IS_ROOT = 1 ]; then
  awk -F: '$2==""{print $1}' /etc/shadow | while read -r u; do finding HIGH "account with empty password: $u"; done
  grep -rhsE '^[^#]*NOPASSWD' /etc/sudoers /etc/sudoers.d | while read -r l; do finding MED "passwordless sudo rule: $l"; done
else
  skip "empty passwords and sudoers rules (need root)"
fi

section "7. Persistence: what starts by itself"
list_persist() {
  crontab -u "$TARGET_USER" -l 2>/dev/null || crontab -l 2>/dev/null
}
list_persist | grep -vE '^\s*(#|$)' | redact >"$WORK/cron"
if [ -s "$WORK/cron" ]; then
  echo "  crontab of $TARGET_USER:"; indent <"$WORK/cron" | indent
  while read -r l; do fact cron "$l"; done <"$WORK/cron"
else
  echo "  crontab of $TARGET_USER: empty"
fi
for f in /etc/cron.d/* /etc/cron.hourly/* /etc/cron.daily/* /etc/systemd/system/*.service /etc/systemd/system/*.timer \
         "$TARGET_HOME"/.config/systemd/user/*.service "$TARGET_HOME"/.config/systemd/user/*.timer \
         "$TARGET_HOME"/.config/autostart/*.desktop; do
  [ -f "$f" ] && [ ! -L "$f" ] || continue
  echo "  $f"
  fact startup "$f $(sha256sum "$f" 2>/dev/null | cut -c1-16)"
done
[ -s /etc/ld.so.preload ] && finding HIGH "/etc/ld.so.preload is not empty (common rootkit hook)"
for f in "$TARGET_HOME"/.{bashrc,profile,bash_profile,bash_login,zshrc,zprofile,xprofile} /etc/profile /etc/bash.bashrc /etc/profile.d/*.sh; do
  [ -r "$f" ] || continue
  grep -nE '(curl|wget)[^|#]*\|[[:space:]]*(ba|z)?sh([[:space:]]|$)|base64[[:space:]]+(-d|--decode)|/dev/tcp/|nc[[:space:]].*-e[[:space:]]' "$f" 2>/dev/null \
    | grep -vE '^[0-9]+:[[:space:]]*#' | redact | while read -r l; do finding HIGH "suspicious shell startup line $f:$l"; done
done

section "8. Suspicious processes"
n=0
for p in /proc/[0-9]*; do
  exe=$(readlink "$p/exe" 2>/dev/null) || continue
  case "$exe" in
    /tmp/.mount_*) finding INFO "pid ${p#/proc/} runs from an AppImage mount: $exe" ;;
    /tmp/*|/var/tmp/*|/dev/shm/*) finding HIGH "pid ${p#/proc/} runs from a temp directory: $exe"; n=$((n+1)) ;;
    /memfd:*) finding INFO "pid ${p#/proc/} runs from memory: $exe" ;;
    *' (deleted)') finding INFO "pid ${p#/proc/} runs a deleted file (usually an upgrade): $exe" ;;
  esac
done
[ $n = 0 ] && echo "  nothing running from temp directories"
[ $IS_ROOT = 1 ] || echo "  (other users' processes are not visible without root)"

section "9. Containers"
if has docker && docker info >/dev/null 2>&1; then
  docker ps -q | while read -r id; do
    # shellcheck disable=SC2016
    info=$(docker inspect -f '{{.Name}}|{{.HostConfig.Privileged}}|{{.HostConfig.NetworkMode}}|{{range .Mounts}}{{.Source}},{{end}}|{{range $p,$b := .NetworkSettings.Ports}}{{range $b}}{{.HostIp}}:{{.HostPort}}>{{$p}} {{end}}{{end}}' "$id")
    IFS='|' read -r name priv net mounts ports <<<"$info"
    name=${name#/}
    echo "  $name  net=$net  ports=${ports:-none}"
    fact container "$name $net $ports"
    [ "$priv" = true ] && finding HIGH "container $name is privileged"
    [ "$net" = host ] && finding MED "container $name uses the host network"
    case ",$mounts" in *docker.sock,*) finding HIGH "container $name mounts the Docker socket" ;; esac
    case ",$mounts" in *,/,*|*,/etc,*|*,/root,*) finding HIGH "container $name mounts a sensitive host path" ;; esac
    case " $ports" in *" 0.0.0.0:"*|*" :::"*) finding HIGH "container $name publishes a port on all interfaces (Docker bypasses ufw)" ;; esac
  done
else
  skip "containers (docker not available to this user)"
fi

section "10. Secret files"
for f in "$TARGET_HOME"/{.netrc,.git-credentials,.npmrc,.pypirc,.pgpass} "$TARGET_HOME"/.aws/credentials \
         "$TARGET_HOME"/.kube/config "$TARGET_HOME"/.docker/config.json "$TARGET_HOME"/.config/gh/hosts.yml; do
  [ -f "$f" ] || continue
  mode=$(stat -c %a "$f"); echo "  $f (mode $mode)"
  [ $((8#$mode & 8#077)) -ne 0 ] && finding MED "$f is accessible to other users (mode $mode)"
done
[ -f "$TARGET_HOME/.git-credentials" ] && finding MED ".git-credentials stores git passwords or tokens in plain text"
# Names and modes only; contents are never read.
envs=$(find "$TARGET_HOME" -maxdepth 4 \( -name node_modules -o -name .cache \) -prune -o -type f -name '.env*' ! -name '*.example' -perm /o=r -print 2>/dev/null | head -20)
if [ -n "$envs" ]; then
  printf '%s\n' "$envs" | indent
  finding LOW "world-readable .env files (matters if the home directory is reachable by others)"
fi
hm=$(stat -c %a "$TARGET_HOME")
[ $((8#$hm & 8#007)) -ne 0 ] && finding LOW "home directory is readable by every local user (mode $hm)"

section "11. File system"
# SUID files that no package owns are the interesting ones.
find / -xdev \( -path /proc -o -path /var/lib/docker -o -path /snap \) -prune -o -type f -perm -4000 -print 2>/dev/null >"$WORK/suid"
echo "  SUID files: $(grep -c . "$WORK/suid")"
while read -r f; do
  fact suid "$f"
  has dpkg || continue
  dpkg -S "$f" >/dev/null 2>&1 || dpkg -S "${f#/usr}" >/dev/null 2>&1 || finding MED "SUID file not owned by any package: $f"
done <"$WORK/suid"
mapfile -t dirs < <(tr ':' '\n' <<<"$PATH" | awk 'NF && !seen[$0]++')
for d in "${dirs[@]}"; do
  [ -d "$d" ] && [ -n "$(find -L "$d" -maxdepth 0 -perm -0002 2>/dev/null)" ] && finding HIGH "world-writable directory in PATH: $d"
done
if has lsblk; then
  lsblk -rno FSTYPE 2>/dev/null | grep -q crypto_LUKS && echo "  disk encryption: LUKS present" \
    || finding LOW "no LUKS disk encryption detected"
fi

section "12. Login history and failures"
has last && last -n 10 -w 2>/dev/null | indent
if has journalctl && { [ $IS_ROOT = 1 ] || id -nG | grep -qwE 'adm|systemd-journal'; }; then
  fails=$(journalctl --since '-7 days' -q 2>/dev/null | grep -cE 'Failed password|authentication failure')
  echo "  authentication failures, last 7 days: $fails"
  [ "$fails" -gt 20 ] && finding MED "$fails authentication failures in 7 days"
else
  skip "authentication log (need root or the adm group)"
fi

section "13. AI agent permissions"
for f in "$TARGET_HOME"/.claude/settings.json "$TARGET_HOME"/.claude/settings.local.json; do
  [ -r "$f" ] || continue
  grep -qE '"defaultMode"[[:space:]]*:[[:space:]]*"bypassPermissions"|"skipDangerousModePermissionPrompt"[[:space:]]*:[[:space:]]*true' "$f" \
    && finding MED "$f lets the agent skip permission prompts"
done
echo "  checked Claude Code settings"

section "Summary"
for level in HIGH MED LOW INFO; do
  printf '  %s: %s\n' "$level" "$(grep -c "^$level"$'\t' "$WORK/findings")"
done
for level in HIGH MED LOW; do
  grep "^$level"$'\t' "$WORK/findings" | while IFS=$'\t' read -r l m; do echo "  [$l] $m"; done
done
echo "  checks skipped: $(grep -c . "$WORK/skipped")"
indent <"$WORK/skipped"

sort -u "$WORK/state" >"$WORK/state.sorted"
if [ -n "$COMPARE" ]; then
  section "Changes since $COMPARE"
  sort -u "$COMPARE" >"$WORK/old"
  comm -13 "$WORK/old" "$WORK/state.sorted" | sed 's/^/  + /'
  comm -23 "$WORK/old" "$WORK/state.sorted" | sed 's/^/  - /'
  cmp -s "$WORK/old" "$WORK/state.sorted" && echo "  no changes"
fi
if [ -n "$STATE_OUT" ]; then
  cp "$WORK/state.sorted" "$STATE_OUT" && echo && echo "snapshot saved: $STATE_OUT"
fi
exit 0
