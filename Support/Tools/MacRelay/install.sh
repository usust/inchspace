#!/bin/sh
# Linux only. Sent on stdin for management, or run from a verified release for
# install/update. Stdout is a protocol, never a diagnostic log.
set -eu
umask 077
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
unset CDPATH ENV BASH_ENV TAR_OPTIONS
unit=inchspace-relay.service
unit_file=/etc/systemd/system/$unit
exe=/usr/local/bin/inchspace-relay
config_dir=/etc/inchspace-relay
config=$config_dir/config.json
marker='# Managed by inchspace relay v1'

# Reject unmanaged services and files, writable parents, links and unit overrides.
secure_dir() {
    [ -d "$1" ] && [ "$(readlink -f "$1")" = "$1" ] && [ "$(stat -c %u "$1")" = 0 ] &&
        [ $((0$(stat -c %a "$1") & 022)) -eq 0 ]
}
managed_file() {
    [ ! -L "$1" ] && [ -f "$1" ] && [ "$(stat -c %u:%a:%h "$1")" = "0:$2:1" ]
}
check_system() {
    [ "$(id -u)" = 0 ] || exit 69
    [ "$(uname -s)" = Linux ] || exit 65
    case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) exit 65 ;; esac
    for cmd in systemctl journalctl sha256sum tar gzip sort awk flock install mktemp readlink stat grep; do
        command -v "$cmd" >/dev/null || exit 66
    done
    sd=$(systemctl --version | awk 'NR==1 {print $2}')
    [ -d /run/systemd/system ] && [ "$sd" -ge 247 ] || exit 66
    for d in /usr/local /etc/systemd/system /run; do secure_dir "$d" || exit 67; done
    if [ -e /usr/local/bin ] || [ -L /usr/local/bin ]; then secure_dir /usr/local/bin || exit 67; fi
}

inspect() {
    state=empty enabled=no revision=new
    fragment=$(systemctl show -p FragmentPath --value "$unit") || exit 66
    drop_ins=$(systemctl show -p DropInPaths --value "$unit") || exit 66
    # Some distributions ship global service defaults (e.g. Fedora's
    # 10-timeout-abort.conf). Refuse unit-specific or local overrides.
    printf '%s\n' "$drop_ins" | awk '{
        for (i = 1; i <= NF; i++)
            if ($i !~ /^\/(usr\/)?lib\/systemd\/system\/service[.]d\/[a-zA-Z0-9_.-]+[.]conf$/) exit 1
    }' || exit 67
    if [ ! -e "$unit_file" ] && [ ! -L "$unit_file" ]; then
        for path in "$config_dir" "$exe"; do [ ! -e "$path" ] && [ ! -L "$path" ] || exit 67; done
        [ -z "$fragment" ] && [ "$(systemctl show -p LoadState --value "$unit")" = not-found ] || exit 67
        return 0
    fi
    [ "$fragment" = "$unit_file" ] && managed_file "$unit_file" 644 &&
        [ "$(head -n 1 "$unit_file")" = "$marker" ] && managed_file "$exe" 755 &&
        secure_dir "$config_dir" && [ "$(stat -c %a "$config_dir")" = 700 ] &&
        managed_file "$config" 600 || exit 67
    state=stopped
    if systemctl is-active --quiet "$unit"; then state=running; fi
    if systemctl is-enabled --quiet "$unit"; then enabled=yes; fi
    # Bind approvals to the exact installed files and running state.
    hashes=$(sha256sum "$exe" "$unit_file" "$config") || exit 70
    revision=$(printf '%s\n%s %s\n' "$hashes" "$state" "$enabled" | sha256sum | awk '{print $1}')
}
report() {
    details=
    if [ "$state" != empty ]; then
        if [ "$state" = running ] && details=$("$exe" status -config "$config" 2>/dev/null); then :
        else
            if [ "$state" = running ]; then state=unhealthy; fi
            details=$("$exe" summary -config "$config" 2>/dev/null) || exit 70
        fi
    fi
    printf 'relay-v1 %s %s %s %s %s\n' "$arch" "$sd" "$state" "$enabled" "$revision"
    if [ -n "$details" ]; then printf '%s\n' "$details"; fi
}

write_unit() {
    cat > "$backup/service" <<'UNIT'
# Managed by inchspace relay v1
[Unit]
Description=Inchspace private relay
After=network.target

[Service]
Type=simple
DynamicUser=yes
LoadCredential=config.json:/etc/inchspace-relay/config.json
# Credential mounts may use named ACLs. Give the daemon a private, mode-0600
# copy in its own ephemeral runtime directory on every start.
RuntimeDirectory=inchspace-relay
RuntimeDirectoryMode=0700
ExecStartPre=install -m 0600 %d/config.json %t/inchspace-relay/config.json
ExecStart=/usr/local/bin/inchspace-relay -config %t/inchspace-relay/config.json
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
UMask=0077
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
LimitCORE=0
StandardOutput=null
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT
}

# Publish only complete files. Spare copies stay in a private directory on /run.
replace_file() {
    staging=$(mktemp "$2.tmp.XXXXXXXX") || return 1
    install -m "$3" "$1" "$staging" && mv -fT "$staging" "$2" || return 1
    staging=
}
wait_ready() {
    for delay in 1 1 1 1 1; do
        sleep "$delay"
        if systemctl is-active --quiet "$unit" && "$exe" status -config "$config" >/dev/null 2>&1; then return 0; fi
    done
    return 1
}
restore() {
    if [ "$before" = empty ]; then
        if [ -e "$unit_file" ]; then
            systemctl stop "$unit" >/dev/null 2>&1 || return 1
            systemctl disable "$unit" >/dev/null 2>&1 || return 1
        fi
        rm -f -- "$unit_file" "$exe" "$config" || return 1
        if [ -d "$config_dir" ]; then rmdir "$config_dir" || return 1; fi
        systemctl daemon-reload || return 1
    else
        install -d -m 0700 "$config_dir" && replace_file "$backup/config" "$config" 0600 &&
            replace_file "$backup/binary" "$exe" 0755 && replace_file "$backup/unit" "$unit_file" 0644 &&
            systemctl daemon-reload || return 1
        if [ "$was_enabled" = yes ]; then systemctl enable "$unit" >/dev/null 2>&1 || return 1
        else systemctl disable "$unit" >/dev/null 2>&1 || return 1; fi
        if [ "$before" = running ]; then systemctl restart "$unit" && wait_ready || return 1
        else systemctl stop "$unit" || return 1; fi
    fi
}
finish() {
    code=$?
    trap - EXIT
    trap '' HUP INT TERM
    set +e
    if [ -n "$staging" ]; then rm -f -- "$staging"; fi
    if [ "$changed" = yes ]; then
        if restore; then code=73
        else
            # Leave the root-only recovery copies in /run if restoration fails.
            if [ -n "$staging" ]; then rm -f -- "$staging"; fi
            exit 74
        fi
    fi
    rm -f -- "$backup/config" "$backup/binary" "$backup/unit" "$backup/service"
    rmdir "$backup" || exit 74
    exit "$code"
}
begin_change() {
    before=$state was_enabled=$enabled staging= changed=no
    backup=$(mktemp -d /run/inchspace-relay-recovery.XXXXXXXX)
    trap finish EXIT
    trap 'exit 1' HUP INT TERM
    if [ "$before" != empty ]; then
        cp "$config" "$backup/config"
        cp "$exe" "$backup/binary"
        cp "$unit_file" "$backup/unit"
    fi
    changed=yes
}

check_number() {
    case "$1" in ''|*[!0-9]*|0*) exit 64 ;; esac
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ] || exit 64
}
check_ports() {
    check_number "$1" 1024 65535
    check_number "$2" 1024 65535
    [ "$1" != "$2" ] && { [ "$2" -lt 49160 ] || [ "$2" -gt 49200 ]; } || exit 64
    # Fail before publishing files if a required TCP/UDP socket is occupied.
    for table in /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; do
        [ -r "$table" ] || continue
        awk -v signal="$(printf ':%04X' "$1")" -v turn="$(printf ':%04X' "$2")" '
          NR>1 && (FILENAME ~ /udp/ || $4 == "0A") && ($2 ~ turn "$" || (FILENAME ~ /tcp/ && $2 ~ signal "$")) {exit 1}
        ' "$table" || exit 72
    done
}
main() {
    action=${1:-}
    check_system
    # Inspect without creating files. Serialize writes across concurrent clients.
    if [ "$action" = inspect ]; then
        if [ -f /run/inchspace-relay-admin.lock ]; then
            exec 9</run/inchspace-relay-admin.lock
            flock -s -n 9 || exit 68
        fi
    else
        exec 9>>/run/inchspace-relay-admin.lock
        flock -n 9 || exit 68
    fi
    inspect
    if [ "$action" = inspect ]; then report; return; fi
    [ "$revision" = "${2:-}" ] || exit 68
    if [ "$state" = empty ] && [ "$action" != install ]; then exit 68; fi
    case "$action" in
        info) "$exe" info -config "$config" 2>/dev/null || exit 70; return ;;
        logs)
            journalctl -u "$unit" --no-pager -n 30 -o cat | awk '/^\{"event":"(started|stopped|joined|left|error)"\}$/ {print}'
            return ;;
        start) systemctl start "$unit" && wait_ready || exit 75 ;;
        restart)
            [ "$state" = running ] || exit 68
            systemctl restart "$unit" && wait_ready || exit 75 ;;
        stop) systemctl stop "$unit" || exit 75 ;;
        rate|block|unblock)
            if [ "$action" = rate ]; then
                check_number "${3:-}" 1 10000
                op=set-rate flag=-mbps
            else
                case "${3:-}" in ''|*[!0-9a-f]*) exit 64 ;; esac
                [ "${#3}" = 64 ] || exit 64
                op=$action flag=-id
            fi
            begin_change
            "$exe" "$op" -config "$config" "$flag" "$3" >/dev/null 2>&1
            if [ "$state" = running ]; then systemctl restart "$unit"; wait_ready; fi ;;
        uninstall)
            begin_change
            systemctl disable --now "$unit" >/dev/null 2>&1
            rm -- "$unit_file" "$exe" "$config"
            rmdir "$config_dir"
            systemctl daemon-reload ;;
        install|update)
            [ "${3:-}" = "$arch" ] || exit 65
            [ -f ./inchspace-relay ] && [ ! -L ./inchspace-relay ] && sha256sum --status -c SHA256SUMS || exit 71
            if [ "$action" = install ]; then
                [ "$state" = empty ] || exit 68
                [ "$#" = 7 ] || exit 64
                case "$4" in ''|*[!0-9.]*) exit 64 ;; esac
                check_ports "$5" "$6"
                check_number "$7" 1 10000
            fi
            begin_change
            if [ ! -d /usr/local/bin ]; then install -d -m 0755 /usr/local/bin; fi
            replace_file ./inchspace-relay "$exe" 0755
            if [ "$action" = install ]; then
                mkdir -m 0700 "$config_dir"
                "$exe" init -config "$config" -host "$4" -port "$5" -turn-port "$6" -mbps "$7" >/dev/null 2>&1
            fi
            write_unit
            replace_file "$backup/service" "$unit_file" 0644
            systemctl daemon-reload
            systemctl enable "$unit" >/dev/null 2>&1
            systemctl restart "$unit"
            wait_ready ;;
        *) exit 64 ;;
    esac
    inspect
    report
    case "$action" in
        install|update|start|restart) [ "$state" = running ] || exit 75 ;;
        rate|block|unblock) [ "$before" = "$state" ] || exit 75 ;;
        uninstall) [ "$state" = empty ] || exit 75 ;;
        stop) [ "$state" = stopped ] || exit 75 ;;
    esac
    changed=no
}
main "$@" </dev/null
