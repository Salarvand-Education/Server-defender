#!/usr/bin/env bash
# Salarvand Server Defender
# SSH-safe baseline setup. The SSH port is changed only after explicit consent,
# firewall preparation, configuration validation, and a rollback-capable
# service restart.
set -Eeuo pipefail
export LC_ALL=C

GREEN='\033[1;32m'
CYAN='\033[1;36m'
RED='\033[1;31m'
YELLOW='\033[1;33m'
RESET='\033[0m'

SSHD_CONFIG="${SERVER_DEFENDER_SSHD_CONFIG:-/etc/ssh/sshd_config}"
SSHD_DROPIN_DIR="${SERVER_DEFENDER_SSHD_DROPIN_DIR:-/etc/ssh/sshd_config.d}"
SSHD_DROPIN="${SERVER_DEFENDER_SSHD_DROPIN:-$SSHD_DROPIN_DIR/99-salarvand-server-defender.conf}"
SOCKET_DROPIN="${SERVER_DEFENDER_SOCKET_DROPIN:-/etc/systemd/system/ssh.socket.d/99-salarvand-server-defender.conf}"
AUTO_UFW_URL="${SERVER_DEFENDER_AUTO_UFW_URL:-https://raw.githubusercontent.com/Salarvand-Education/Auto-ufw/main/ufw.sh}"
ABUSE_URL="${SERVER_DEFENDER_ABUSE_URL:-https://raw.githubusercontent.com/Salarvand-Education/Hetzner-Abuse/main/Abuse.sh}"

BACKUP_DIR=""
TRANSACTION_ACTIVE=0
CURRENT_PORTS=()
NEW_PORT=""
SSH_SERVICE=""
SSHD_BIN=""
SOCKET_ACTIVE=0

log() {
    local level="$1"
    shift
    case "$level" in
        INFO)    echo -e "${CYAN}[INFO]${RESET} $*" ;;
        SUCCESS) echo -e "${GREEN}[OK]${RESET} $*" ;;
        WARNING) echo -e "${YELLOW}[WARNING]${RESET} $*" ;;
        ERROR)   echo -e "${RED}[ERROR]${RESET} $*" >&2 ;;
    esac
}

valid_port() {
    local port="${1:-}"
    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    (( 10#$port >= 1 && 10#$port <= 65535 ))
}

confirm() {
    local prompt="$1" default="${2:-N}" answer
    [[ -t 0 ]] || return 1
    if [[ "$default" == "Y" ]]; then
        read -r -p "$prompt [Y/n]: " answer
        [[ -z "$answer" || "$answer" == [yY] ]]
    else
        read -r -p "$prompt [y/N]: " answer
        [[ "$answer" == [yY] ]]
    fi
}

require_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        log ERROR "Run this script as root (for example: sudo bash install.sh)."
        exit 1
    fi
}

ensure_prerequisites() {
    if ! command -v curl >/dev/null 2>&1; then
        log INFO "curl is required; installing it with visible apt output..."
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y curl
    fi
}

find_sshd() {
    if command -v sshd >/dev/null 2>&1; then
        SSHD_BIN=$(command -v sshd)
    elif [[ -x /usr/sbin/sshd ]]; then
        SSHD_BIN=/usr/sbin/sshd
    else
        SSHD_BIN=""
    fi
}

detect_ssh_service() {
    local service
    for service in ssh sshd; do
        if systemctl list-unit-files "${service}.service" --no-legend 2>/dev/null | awk '{print $1}' | grep -qx "${service}.service"; then
            SSH_SERVICE="$service"
            return 0
        fi
    done
    # Debian/Ubuntu use ssh.service; RHEL-family systems normally use sshd.
    if [[ -r /etc/debian_version ]]; then
        SSH_SERVICE=ssh
    else
        SSH_SERVICE=sshd
    fi
}

detect_ssh_ports() {
    local ports=() port
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        port=$(awk '{print $4}' <<<"$SSH_CONNECTION")
        valid_port "$port" && ports+=("$port")
    fi

    find_sshd
    if [[ -n "$SSHD_BIN" ]]; then
        while read -r port; do
            valid_port "$port" && ports+=("$port")
        done < <("$SSHD_BIN" -T 2>/dev/null | awk '$1 == "port" {print $2}' || true)
    fi

    if [[ -r "$SSHD_CONFIG" ]]; then
        while read -r port; do
            valid_port "$port" && ports+=("$port")
        done < <(
            awk '
                /^[[:space:]]*#/ { next }
                tolower($1) == "port" && $2 ~ /^[0-9]+$/ { print $2 }
            ' "$SSHD_CONFIG" 2>/dev/null || true
        )
    fi

    if [[ ${#ports[@]} -eq 0 ]]; then
        ports=(22)
    fi
    mapfile -t CURRENT_PORTS < <(printf '%s\n' "${ports[@]}" | sort -nu)
}

download_script() {
    local url="$1" destination="$2"
    curl -fsSL --retry 3 --retry-delay 2 "$url" -o "$destination"
    [[ -s "$destination" ]]
    bash -n "$destination"
}

backup_file() {
    local path="$1" key backup
    key="${path//\//_}"
    backup="$BACKUP_DIR/$key"
    if [[ -e "$path" ]]; then
        cp -a "$path" "$backup"
        printf '%s|%s\n' "$path" "$backup" >> "$BACKUP_DIR/manifest"
    else
        printf '%s|\n' "$path" >> "$BACKUP_DIR/manifest"
    fi
}

rollback_ssh_change() {
    [[ "$TRANSACTION_ACTIVE" -eq 1 ]] || return 0
    TRANSACTION_ACTIVE=0
    set +e
    log WARNING "Restoring the previous SSH configuration..."
    local path backup
    if [[ -f "$BACKUP_DIR/manifest" ]]; then
        tac "$BACKUP_DIR/manifest" | while IFS='|' read -r path backup; do
            if [[ -n "$backup" && -e "$backup" ]]; then
                mkdir -p "$(dirname "$path")"
                cp -a "$backup" "$path"
            else
                rm -f "$path"
            fi
        done
    fi
    systemctl daemon-reload >/dev/null 2>&1
    if [[ "$SOCKET_ACTIVE" -eq 1 ]]; then
        systemctl restart ssh.socket >/dev/null 2>&1
    fi
    if [[ -n "$SSH_SERVICE" ]]; then
        systemctl restart "${SSH_SERVICE}.service" >/dev/null 2>&1
    fi
    log WARNING "Rollback finished. Existing SSH sessions were not intentionally closed."
    set -e
}

on_error() {
    local rc=$?
    if [[ "$TRANSACTION_ACTIVE" -eq 1 ]]; then
        rollback_ssh_change
    fi
    log ERROR "Server Defender stopped because a required step failed (exit $rc)."
    exit "$rc"
}
trap 'on_error $?' ERR
trap 'rollback_ssh_change; exit 130' INT TERM

port_is_listening() {
    local port="$1"
    command -v ss >/dev/null 2>&1 || return 0
    ss -H -ltn 2>/dev/null | awk -v suffix=":$port" '
        { address=$4; if (index(address, suffix) == length(address) - length(suffix) + 1) found=1 }
        END { exit(found ? 0 : 1) }
    '
}

prepare_firewall_for_ports() {
    local -a ports=("$@")
    local tmp_ufw port
    tmp_ufw=$(mktemp /tmp/salarvand-ufw.XXXXXX.sh)
    log INFO "Preparing firewall rules before changing SSH..."
    if ! download_script "$AUTO_UFW_URL" "$tmp_ufw"; then
        rm -f "$tmp_ufw"
        log ERROR "Could not download the UFW helper; SSH was not changed."
        return 1
    fi

    local -a args=()
    for port in "${ports[@]}"; do
        valid_port "$port" || continue
        args+=(--allow-ssh-port "$port")
    done
    if ! bash "$tmp_ufw" "${args[@]}"; then
        rm -f "$tmp_ufw"
        log ERROR "Could not prepare UFW rules; SSH was not changed."
        return 1
    fi
    rm -f "$tmp_ufw"

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        for port in "${ports[@]}"; do
            valid_port "$port" || continue
            firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null
        done
        firewall-cmd --reload >/dev/null
        log SUCCESS "firewalld also allows the old and new SSH ports."
    fi
}

write_ssh_transition_config() {
    local new_port="$1"
    mkdir -p "$BACKUP_DIR"
    : > "$BACKUP_DIR/manifest"
    TRANSACTION_ACTIVE=1

    if [[ -d "$SSHD_DROPIN_DIR" ]] && grep -Eq '^[[:space:]]*Include[[:space:]]+.*sshd_config\.d' "$SSHD_CONFIG" 2>/dev/null; then
        backup_file "$SSHD_DROPIN"
        mkdir -p "$SSHD_DROPIN_DIR"
        printf '# Managed by Salarvand Server Defender.\n# Keep the old port during the transition so a failed test cannot lock out SSH.\nPort %s\n' "$new_port" > "$SSHD_DROPIN"
    else
        backup_file "$SSHD_CONFIG"
        printf '\n# BEGIN Salarvand Server Defender - safe SSH transition\nPort %s\n# END Salarvand Server Defender\n' "$new_port" >> "$SSHD_CONFIG"
    fi

    if [[ "$SOCKET_ACTIVE" -eq 1 ]]; then
        backup_file "$SOCKET_DROPIN"
        mkdir -p "$(dirname "$SOCKET_DROPIN")"
        {
            echo '[Socket]'
            echo 'ListenStream='
            local port
            for port in "${CURRENT_PORTS[@]}" "$new_port"; do
                valid_port "$port" && printf 'ListenStream=%s\n' "$port"
            done
        } > "$SOCKET_DROPIN"
    fi
}

restart_ssh_safely() {
    local new_port="$1"
    find_sshd
    if [[ -z "$SSHD_BIN" ]]; then
        log ERROR "sshd was not found; cannot validate the new configuration."
        return 1
    fi
    mkdir -p /run/sshd
    log INFO "Validating sshd configuration with 'sshd -t'..."
    "$SSHD_BIN" -t

    if [[ "$SOCKET_ACTIVE" -eq 1 ]]; then
        systemctl daemon-reload
        systemctl restart ssh.socket
        if systemctl is-active --quiet "${SSH_SERVICE}.service" 2>/dev/null; then
            systemctl restart "${SSH_SERVICE}.service"
        fi
    else
        systemctl restart "${SSH_SERVICE}.service"
    fi

    sleep 1
    if ! port_is_listening "$new_port"; then
        log ERROR "The SSH service did not start listening on port $new_port."
        return 1
    fi
    return 0
}

change_ssh_port() {
    local requested_port="${1:-}" port
    detect_ssh_ports
    log INFO "Detected SSH port(s): ${CURRENT_PORTS[*]}"

    if [[ -z "$requested_port" ]]; then
        if [[ ! -t 0 ]]; then
            log INFO "Non-interactive session: SSH port will not be changed."
            return 0
        fi
        if ! confirm "Do you want to change the SSH port? (default: No)" N; then
            log INFO "Keeping the current SSH port."
            return 0
        fi
        read -r -p "Enter the new SSH port (1-65535): " requested_port
    fi

    if ! valid_port "$requested_port"; then
        log ERROR "Invalid SSH port: $requested_port"
        return 1
    fi
    NEW_PORT="$requested_port"
    for port in "${CURRENT_PORTS[@]}"; do
        if [[ "$port" == "$NEW_PORT" ]]; then
            log INFO "Port $NEW_PORT is already active; no SSH change is needed."
            return 0
        fi
    done

    if [[ -t 0 ]]; then
        log WARNING "If this server is behind a provider/cloud firewall, allow ${NEW_PORT}/tcp there before continuing."
        if ! confirm "I have allowed ${NEW_PORT}/tcp and want to continue" N; then
            log INFO "SSH change cancelled. No SSH configuration was modified."
            return 0
        fi
    fi

    detect_ssh_service
    if systemctl is-active --quiet ssh.socket 2>/dev/null; then
        SOCKET_ACTIVE=1
        log INFO "Detected systemd SSH socket activation."
    fi

    local -a firewall_ports=("${CURRENT_PORTS[@]}" "$NEW_PORT")
    prepare_firewall_for_ports "${firewall_ports[@]}"

    BACKUP_DIR=$(mktemp -d /tmp/server-defender-backup.XXXXXX)
    write_ssh_transition_config "$NEW_PORT"
    if ! restart_ssh_safely "$NEW_PORT"; then
        rollback_ssh_change
        log ERROR "SSH change was rolled back. The previous port(s) should remain available."
        return 1
    fi
    TRANSACTION_ACTIVE=0

    log SUCCESS "SSH is now listening on both the old port(s) and new port $NEW_PORT."
    echo
    echo -e "${YELLOW}Important:${RESET} open a NEW terminal and test:"
    echo -e "  ${CYAN}ssh -p $NEW_PORT <user>@<server-ip>${RESET}"
    echo -e "The old port(s) (${CURRENT_PORTS[*]}) remain enabled as a fallback."
    echo -e "After a successful test, remove the old Port/ListenStream entries manually."
    echo
}

install_abuse_defender() {
    local tmp_abuse
    tmp_abuse=$(mktemp /tmp/salarvand-abuse.XXXXXX.sh)
    log INFO "Downloading and validating the Hetzner Abuse helper..."
    if ! download_script "$ABUSE_URL" "$tmp_abuse"; then
        rm -f "$tmp_abuse"
        log WARNING "Hetzner Abuse helper could not be downloaded; SSH settings are unaffected."
        return 1
    fi
    if bash "$tmp_abuse" --apply --profile safe --non-interactive; then
        log SUCCESS "Hetzner Abuse protection is configured."
    else
        log WARNING "Hetzner Abuse setup failed. Review the visible apt/network errors above."
    fi
    rm -f "$tmp_abuse"
}

offer_ufw_manager() {
    [[ -t 0 ]] || return 0
    if confirm "Do you want to open the UFW manager now? (default: No)" N; then
        local tmp_ufw
        tmp_ufw=$(mktemp /tmp/salarvand-ufw-manager.XXXXXX.sh)
        if download_script "$AUTO_UFW_URL" "$tmp_ufw"; then
            bash "$tmp_ufw"
        fi
        rm -f "$tmp_ufw"
    fi
}

main() {
    require_root
    ensure_prerequisites
    echo -e "${CYAN}=== Salarvand Server Defender ===${RESET}"
    detect_ssh_ports

    if [[ -n "${SERVER_DEFENDER_SSH_PORT:-}" ]]; then
        change_ssh_port "$SERVER_DEFENDER_SSH_PORT"
    else
        change_ssh_port
    fi

    if [[ -t 0 ]]; then
        if confirm "Install/update Hetzner Abuse protection? (default: Yes)" Y; then
            install_abuse_defender || true
        fi
    elif [[ "${SERVER_DEFENDER_APPLY_ABUSE:-0}" == "1" ]]; then
        install_abuse_defender || true
    fi

    offer_ufw_manager

    echo
    log SUCCESS "Server Defender finished."
    if [[ -n "$NEW_PORT" ]]; then
        log INFO "New SSH port: $NEW_PORT (old port(s) intentionally remain as fallback)."
    fi
}

if [[ "${SERVER_DEFENDER_LIB:-0}" != "1" ]]; then
    main "$@"
fi