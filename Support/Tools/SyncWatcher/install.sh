#!/bin/sh
set -eu
# Run on the Linux server, not on the Mac.
action=install
watch_path=
service_user=${SUDO_USER:-root}
if [ "${1:-}" = uninstall ]; then action=uninstall; shift; fi
while [ "$#" -gt 0 ]; do
 case "$1" in
  --path) watch_path=${2:?missing directory}; shift 2 ;;
  --user) service_user=${2:?missing user}; shift 2 ;;
  *) echo "Usage: $0 [uninstall] --path /absolute/directory [--user ssh-user]" >&2; exit 2 ;;
 esac
done
[ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] || { echo 'Linux AMD64 (x86_64) is required.' >&2; exit 1; }
[ "$(id -u)" = 0 ] || { echo 'Installation requires root or passwordless sudo.' >&2; exit 1; }
command -v systemctl >/dev/null || { echo 'systemd/systemctl is not available.' >&2; exit 1; }
[ -d /run/systemd/system ] || { echo 'systemd is not running as the system service manager.' >&2; exit 1; }
case "$watch_path" in /*) ;; *) echo '--path must be an absolute existing directory.' >&2; exit 2;; esac
case "$watch_path" in *'
'*|*'
'*) echo 'Directory must not contain newlines.' >&2; exit 2;; esac
case "$service_user" in ''|*[!a-zA-Z0-9_.-]*|-*) echo 'Invalid service user.' >&2; exit 2;; esac
id "$service_user" >/dev/null
watch_path=$(readlink -f -- "$watch_path")
[ -d "$watch_path" ] || { echo 'Watch directory does not exist.' >&2; exit 1; }
source_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
service_id=$("$source_dir/inchspace-sync-watch" --service-id --path "$watch_path")
case "$service_id" in ''|*[!0-9a-f]*) echo 'Invalid service identifier.' >&2; exit 1;; esac
unit="inchspace-sync-$service_id.service"
unit_path="/etc/systemd/system/$unit"
if [ "$action" = uninstall ]; then
 systemctl disable --now "$unit"
 rm -f -- "$unit_path"
 systemctl daemon-reload
 printf 'Removed %s. The shared executable and synchronized files are retained.\n' "$unit"
 exit 0
fi
command -v rsync >/dev/null || { echo 'rsync is required; install it with your system package manager first.' >&2; exit 1; }
# Verify the chosen runtime user can traverse/read the root before enabling the service.
if command -v runuser >/dev/null; then runuser -u "$service_user" -- test -r "$watch_path"; runuser -u "$service_user" -- test -x "$watch_path"; fi
install -d -m 0755 /usr/local/bin
install -m 0755 "$source_dir/inchspace-sync-watch" /usr/local/bin/inchspace-sync-watch
escaped_path=$(printf '%s' "$watch_path" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/%/%%/g' -e 's/\$/$$/g')
unit_temp=$(mktemp /etc/systemd/system/.inchspace-sync.XXXXXX)
trap 'rm -f "$unit_temp"' EXIT HUP INT TERM
cat > "$unit_temp" <<UNIT
# Managed by inchspace sync watcher installer
[Unit]
Description=inchspace file watcher ($service_id)
After=local-fs.target

[Service]
Type=simple
User=$service_user
ExecStart=/usr/local/bin/inchspace-sync-watch --daemon --path "$escaped_path" --debounce-ms 800
Restart=on-failure
RestartSec=3
TimeoutStopSec=10
RuntimeDirectory=inchspace-sync-$service_id
RuntimeDirectoryMode=0700
UMask=0077
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=true
RestrictAddressFamilies=AF_UNIX
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT
chmod 0644 "$unit_temp"
mv -f -- "$unit_temp" "$unit_path"
systemctl daemon-reload
systemctl enable "$unit"
systemctl restart "$unit"
# Give initialization a moment; report permission/watch-limit errors in the installer output.
sleep 1
systemctl is-active --quiet "$unit" || { journalctl -u "$unit" -n 20 --no-pager >&2; exit 1; }
printf 'Installed and started: %s\nStatus: systemctl status %s\nLogs: journalctl -u %s -f\n' "$unit" "$unit" "$unit"
