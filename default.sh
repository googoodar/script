#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

# Debian 12 VPS initialization script.
# Usage examples:
#   sudo bash debian12-vps-init-optimized.sh
#   sudo bash debian12-vps-init-optimized.sh --port 45678 --timezone Asia/Shanghai
#   sudo SSH_PORT=45678 MY_SSH_KEY='ssh-ed25519 ...' bash debian12-vps-init-optimized.sh

DEFAULT_SSH_PORT=45678
SSH_PORT="${SSH_PORT:-}"
TIMEZONE="${TIMEZONE:-Asia/Shanghai}"
DO_UPGRADE="${DO_UPGRADE:-1}"
RESET_UFW="${RESET_UFW:-0}"
ENABLE_AUTO_UPDATES="${ENABLE_AUTO_UPDATES:-1}"

MY_SSH_KEY="${MY_SSH_KEY:-ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDL/1jPyO2541/jQke/iO0CfGHjToPWxsmOIIWse3ExROv5ijRyux9RWncVvgp7vsYiUJ/qBNarUdzDuWGkIX+lXNvC/h6JSvkxYsP5ipC4maf64P3UMRpcWSBfCDNEq3LuL9gnRNhV9lFDyWRcG2TdzHFXtYSf1+jmKgvCR0X+WreH2ruTMez1ac59qDFQ+s65QfqkRza6/vkBAlNprZzTrkByS5vkS2EqN7IZccKsx2f+LJqxJmuBGLT9ed1wBGNcBiybBW/61hiNhF6M6v5DnyG3WtNxxID2DAOlWk0ujdYEMm3Dp4bkm0hq3waV/SEBrGWDtTl3rnETWSiiFZTx ssh-key-2025-08-17}"

if [[ -t 1 ]]; then
  GREEN=$'\033[0;32m'
  YELLOW=$'\033[1;33m'
  RED=$'\033[0;31m'
  NC=$'\033[0m'
else
  GREEN=''
  YELLOW=''
  RED=''
  NC=''
fi

trap 'rc=$?; echo "${RED}ERROR${NC}: line ${LINENO} failed: ${BASH_COMMAND}" >&2; exit "$rc"' ERR

log() { echo "${GREEN}==>${NC} $*"; }
warn() { echo "${YELLOW}WARN:${NC} $*" >&2; }
die() { echo "${RED}ERROR:${NC} $*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: sudo bash debian12-vps-init-optimized.sh [options]

Options:
  --port PORT          SSH port to configure. Default: 45678
  --timezone TZ        Time zone. Default: Asia/Shanghai
  --key PUBLIC_KEY     SSH public key to add for root login.
  --no-upgrade         Run apt update and package install only, without apt upgrade.
  --no-auto-updates    Do not enable unattended security upgrades.
  --reset-ufw          Reset existing UFW rules before adding SSH/HTTP/HTTPS rules.
  -h, --help           Show this help.

Environment variables:
  SSH_PORT, TIMEZONE, MY_SSH_KEY, DO_UPGRADE, RESET_UFW, ENABLE_AUTO_UPDATES
EOF
}

require_value() {
  local option="$1"
  local value="${2:-}"
  [[ -n "$value" ]] || die "Missing value for ${option}"
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --port)
        require_value "$1" "${2:-}"
        SSH_PORT="$2"
        shift 2
        ;;
      --port=*)
        SSH_PORT="${1#*=}"
        shift
        ;;
      --timezone)
        require_value "$1" "${2:-}"
        TIMEZONE="$2"
        shift 2
        ;;
      --timezone=*)
        TIMEZONE="${1#*=}"
        shift
        ;;
      --key)
        require_value "$1" "${2:-}"
        MY_SSH_KEY="$2"
        shift 2
        ;;
      --key=*)
        MY_SSH_KEY="${1#*=}"
        shift
        ;;
      --no-upgrade)
        DO_UPGRADE=0
        shift
        ;;
      --no-auto-updates)
        ENABLE_AUTO_UPDATES=0
        shift
        ;;
      --reset-ufw)
        RESET_UFW=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown option: $1"
        ;;
    esac
  done
}

require_root() {
  [[ "${EUID}" -eq 0 ]] || die "Please run as root, for example: sudo bash $0"
}

check_debian() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    if [[ "${ID:-}" != "debian" || "${VERSION_ID:-}" != 12* ]]; then
      warn "This script is tuned for Debian 12. Detected: ${PRETTY_NAME:-unknown}."
    fi
  else
    warn "Cannot read /etc/os-release; continuing anyway."
  fi
}

validate_port() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] || die "SSH port must be numeric: ${port}"
  local port_num=$((10#$port))
  (( port_num >= 22 && port_num <= 65535 )) || die "SSH port must be between 22 and 65535: ${port}"
  SSH_PORT="$port_num"
}

choose_ssh_port() {
  if [[ -z "$SSH_PORT" && -t 0 ]]; then
    read -r -p "SSH port [${DEFAULT_SSH_PORT}]: " SSH_PORT
  fi
  SSH_PORT="${SSH_PORT:-$DEFAULT_SSH_PORT}"
  validate_port "$SSH_PORT"
}

validate_timezone() {
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl list-timezones | grep -Fx "$TIMEZONE" >/dev/null || die "Invalid timezone: ${TIMEZONE}"
  fi
}

apt_install_packages() {
  export DEBIAN_FRONTEND=noninteractive
  export APT_LISTCHANGES_FRONTEND=none

  log "Updating apt package index"
  apt-get update

  if [[ "$DO_UPGRADE" == "1" ]]; then
    log "Upgrading installed packages"
    apt-get -y upgrade
  fi

  local packages=(
    ca-certificates
    curl
    wget
    openssh-client
    openssh-server
    ufw
    fail2ban
    sudo
    vim
    nano
    htop
  )

  if [[ "$ENABLE_AUTO_UPDATES" == "1" ]]; then
    packages+=(unattended-upgrades)
  fi

  log "Installing base packages"
  apt-get install -y --no-install-recommends "${packages[@]}"
}

configure_timezone() {
  validate_timezone
  log "Setting timezone to ${TIMEZONE}"
  timedatectl set-timezone "$TIMEZONE"
  timedatectl set-ntp true >/dev/null 2>&1 || true
}

validate_ssh_key() {
  [[ -n "$MY_SSH_KEY" ]] || die "MY_SSH_KEY is empty"

  local tmp_key
  tmp_key="$(mktemp)"
  printf '%s\n' "$MY_SSH_KEY" > "$tmp_key"
  if ! ssh-keygen -lf "$tmp_key" >/dev/null 2>&1; then
    rm -f "$tmp_key"
    die "MY_SSH_KEY is not a valid SSH public key"
  fi
  rm -f "$tmp_key"
}

install_root_ssh_key() {
  validate_ssh_key

  local ssh_dir="/root/.ssh"
  local auth_keys="${ssh_dir}/authorized_keys"

  log "Installing root SSH public key"
  install -d -m 0700 -o root -g root "$ssh_dir"
  touch "$auth_keys"
  chown root:root "$auth_keys"
  chmod 0600 "$auth_keys"

  if grep -qxF -- "$MY_SSH_KEY" "$auth_keys"; then
    log "SSH public key already exists in authorized_keys"
  else
    printf '%s\n' "$MY_SSH_KEY" >> "$auth_keys"
    log "SSH public key appended to authorized_keys"
  fi
}

configure_auto_updates() {
  [[ "$ENABLE_AUTO_UPDATES" == "1" ]] || return 0

  log "Enabling unattended upgrades"
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  systemctl enable --now unattended-upgrades.service >/dev/null 2>&1 || true
}

configure_bbr() {
  log "Enabling TCP BBR"
  install -d -m 0755 /etc/sysctl.d
  cat > /etc/sysctl.d/99-vps-init-bbr.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

  if ! sysctl --system >/dev/null; then
    warn "sysctl --system reported an error. Continuing, but BBR may not be active on this kernel."
  fi

  local current_cc
  current_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"
  if [[ "$current_cc" != "bbr" ]]; then
    warn "BBR was configured but is not active yet. Current congestion control: ${current_cc:-unknown}"
  fi
}

backup_file() {
  local file="$1"
  [[ -f "$file" ]] || return 0

  local backup="${file}.bak.$(date +%Y%m%d-%H%M%S).$$"
  cp -a "$file" "$backup"
  log "Backup created: ${backup}"
}

ensure_sshd_include() {
  local sshd_config="/etc/ssh/sshd_config"
  install -d -m 0755 /etc/ssh/sshd_config.d

  if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$sshd_config"; then
    backup_file "$sshd_config"

    local tmp_config
    tmp_config="$(mktemp)"
    {
      printf '%s\n' 'Include /etc/ssh/sshd_config.d/*.conf'
      cat "$sshd_config"
    } > "$tmp_config"
    install -m 0644 -o root -g root "$tmp_config" "$sshd_config"
    rm -f "$tmp_config"
  fi
}

render_sshd_settings() {
  cat <<EOF
Port ${SSH_PORT}
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PermitRootLogin prohibit-password
UsePAM yes
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
EOF
}

prepend_sshd_managed_block() {
  local sshd_config="$1"
  local tmp_config

  backup_file "$sshd_config"
  tmp_config="$(mktemp)"
  {
    printf '%s\n' '# BEGIN vps-init-managed'
    render_sshd_settings
    printf '%s\n\n' '# END vps-init-managed'
    awk '
      /^# BEGIN vps-init-managed$/ { skip = 1; next }
      /^# END vps-init-managed$/ { skip = 0; next }
      skip != 1 { print }
    ' "$sshd_config"
  } > "$tmp_config"
  install -m 0644 -o root -g root "$tmp_config" "$sshd_config"
  rm -f "$tmp_config"
}

sshd_effective_value() {
  local key="$1"
  local sshd_bin="$2"
  local sshd_config="$3"

  "$sshd_bin" -T -f "$sshd_config" | awk -v key="$key" '
    $1 == key && value == "" { value = $2 }
    END {
      if (value != "") {
        print value
      } else {
        exit 1
      }
    }
  '
}

sshd_dropin_is_effective() {
  local sshd_bin="$1"
  local sshd_config="$2"
  local effective_port
  local effective_password
  local effective_kbd

  effective_port="$(sshd_effective_value port "$sshd_bin" "$sshd_config" || true)"
  effective_password="$(sshd_effective_value passwordauthentication "$sshd_bin" "$sshd_config" || true)"
  effective_kbd="$(sshd_effective_value kbdinteractiveauthentication "$sshd_bin" "$sshd_config" || true)"

  [[ "$effective_port" == "$SSH_PORT" && "$effective_password" == "no" && "$effective_kbd" == "no" ]]
}

configure_sshd() {
  local sshd_config="/etc/ssh/sshd_config"
  local dropin="/etc/ssh/sshd_config.d/00-vps-init.conf"
  local sshd_bin

  log "Configuring OpenSSH"
  ensure_sshd_include
  backup_file "$dropin"

  {
    cat <<'EOF'
# Managed by debian12-vps-init-optimized.sh
EOF
    render_sshd_settings
  } > "$dropin"
  chown root:root "$dropin"
  chmod 0644 "$dropin"

  install -d -m 0755 /run/sshd
  sshd_bin="$(command -v sshd || printf '%s' /usr/sbin/sshd)"

  if ! "$sshd_bin" -t -f "$sshd_config"; then
    rm -f "$dropin"
    die "OpenSSH config validation failed. Removed ${dropin}; SSH was not restarted."
  fi

  if ! sshd_dropin_is_effective "$sshd_bin" "$sshd_config"; then
    warn "OpenSSH drop-in was not fully effective. Prepending a managed block to ${sshd_config}."
    prepend_sshd_managed_block "$sshd_config"

    if ! "$sshd_bin" -t -f "$sshd_config"; then
      die "OpenSSH config validation failed after managed block update. SSH was not restarted."
    fi
  fi
}

configure_ufw() {
  log "Configuring UFW firewall"

  if [[ "$RESET_UFW" == "1" ]]; then
    warn "Resetting existing UFW rules because --reset-ufw was used"
    ufw --force reset
  fi

  ufw default deny incoming
  ufw default allow outgoing
  ufw allow "${SSH_PORT}/tcp" comment 'SSH'
  ufw allow 80/tcp comment 'HTTP'
  ufw allow 443/tcp comment 'HTTPS'
  ufw --force enable
}

restart_ssh() {
  log "Enabling and reloading SSH service"
  systemctl enable ssh >/dev/null 2>&1 || true
  systemctl reload ssh || systemctl restart ssh
}

configure_fail2ban() {
  log "Configuring Fail2Ban for SSH"
  install -d -m 0755 /etc/fail2ban/jail.d

  cat > /etc/fail2ban/jail.d/sshd.local <<EOF
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
bantime = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
port = ${SSH_PORT}
backend = systemd
EOF

  fail2ban-client -t
  systemctl enable fail2ban >/dev/null 2>&1 || true
  systemctl restart fail2ban
}

cleanup_packages() {
  log "Removing unused packages"
  apt-get -y autoremove >/dev/null
}

print_summary() {
  cat <<EOF

${GREEN}VPS initialization complete.${NC}

Summary:
  SSH port:        ${SSH_PORT}
  SSH login:       root key login enabled, password login disabled
  Timezone:        ${TIMEZONE}
  Firewall:        UFW enabled; allowed ${SSH_PORT}/tcp, 80/tcp, 443/tcp
  Fail2Ban:        enabled for sshd with systemd backend
  TCP BBR:         configured via /etc/sysctl.d/99-vps-init-bbr.conf
  Auto updates:    ${ENABLE_AUTO_UPDATES}

Before closing this terminal, test a second SSH session:
  ssh -p ${SSH_PORT} root@YOUR_SERVER_IP
EOF

  if [[ -f /var/run/reboot-required ]]; then
    warn "A reboot is recommended: /var/run/reboot-required exists."
  fi
}

main() {
  parse_args "$@"
  require_root
  choose_ssh_port
  check_debian

  apt_install_packages
  configure_timezone
  install_root_ssh_key
  configure_auto_updates
  configure_bbr
  configure_sshd
  configure_ufw
  restart_ssh
  configure_fail2ban
  cleanup_packages
  print_summary
}

main "$@"
