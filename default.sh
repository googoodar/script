#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

# Debian 12 VPS initialization script.
# Usage examples:
#   sudo bash default.sh
#   sudo bash default.sh --port 45678 --timezone Asia/Shanghai
#   sudo SSH_PORT=45678 MY_SSH_KEY='ssh-ed25519 ...' bash default.sh
#   sudo bash default.sh --swap 2G --no-fail2ban

DEFAULT_SSH_PORT=45678
SSH_PORT="${SSH_PORT:-}"
TIMEZONE="${TIMEZONE:-Asia/Shanghai}"
DO_UPGRADE="${DO_UPGRADE:-1}"
RESET_UFW="${RESET_UFW:-0}"
ENABLE_AUTO_UPDATES="${ENABLE_AUTO_UPDATES:-1}"
ENABLE_FAIL2BAN="${ENABLE_FAIL2BAN:-1}"
SWAP_SIZE="${SWAP_SIZE:-auto}"
JOURNAL_MAX_USE="${JOURNAL_MAX_USE:-100M}"

MY_SSH_KEY="${MY_SSH_KEY:-ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDL/1jPyO2541/jQke/iO0CfGHjToPWxsmOIIWse3ExROv5ijRyux9RWncVvgp7vsYiUJ/qBNarUdzDuWGkIX+lXNvC/h6JSvkxYsP5ipC4maf64P3UMRpcWSBfCDNEq3LuL9gnRNhV9lFDyWRcG2TdzHFXtYSf1+jmKgvCR0X+WreH2ruTMez1ac59qDFQ+s65QfqkRza6/vkBAlNprZzTrkByS5vkS2EqN7IZccKsx2f+LJqxJmuBGLT9ed1wBGNcBiybBW/61hiNhF6M6v5DnyG3WtNxxID2DAOlWk0ujdYEMm3Dp4bkm0hq3waV/SEBrGWDtTl3rnETWSiiFZTx ssh-key-2025-08-17}"

SWAP_SUMMARY="skipped"
JOURNAL_SUMMARY="skipped"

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
Usage: sudo bash default.sh [options]

Options:
  --port PORT              SSH port to configure. Default: 45678
  --timezone TZ            Time zone. Default: Asia/Shanghai
  --key PUBLIC_KEY         SSH public key to add for root login.
  --swap SIZE              Swap file size: auto, 512M, 1G, 2G, or 0/off. Default: auto
  --no-swap                Disable swap file creation.
  --journal-max-size SIZE  Max systemd-journald disk usage (e.g. 100M, or 0/off). Default: 100M
  --no-upgrade             Run apt update and package install only, without apt upgrade.
  --no-auto-updates        Do not enable unattended security upgrades.
  --no-fail2ban            Do not install or configure Fail2Ban.
  --reset-ufw              Reset existing UFW rules before adding SSH/HTTP/HTTPS rules.
  -h, --help               Show this help.

Environment variables:
  SSH_PORT, TIMEZONE, MY_SSH_KEY, DO_UPGRADE, RESET_UFW,
  ENABLE_AUTO_UPDATES, ENABLE_FAIL2BAN, SWAP_SIZE, JOURNAL_MAX_USE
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
      --swap)
        require_value "$1" "${2:-}"
        SWAP_SIZE="$2"
        shift 2
        ;;
      --swap=*)
        SWAP_SIZE="${1#*=}"
        shift
        ;;
      --no-swap)
        SWAP_SIZE="0"
        shift
        ;;
      --journal-max-size)
        require_value "$1" "${2:-}"
        JOURNAL_MAX_USE="$2"
        shift 2
        ;;
      --journal-max-size=*)
        JOURNAL_MAX_USE="${1#*=}"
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
      --no-fail2ban)
        ENABLE_FAIL2BAN=0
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
    iproute2
    openssh-client
    openssh-server
    systemd-timesyncd
    ufw
    sudo
    vim
    nano
    htop
  )

  if [[ "$ENABLE_FAIL2BAN" == "1" ]]; then
    packages+=(fail2ban python3-systemd)
  fi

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
  systemctl enable --now systemd-timesyncd >/dev/null 2>&1 || true
  timedatectl set-ntp true >/dev/null 2>&1 || warn "Could not enable NTP via timedatectl."
}

parse_swap_mb() {
  local spec="$1"
  if [[ "$spec" =~ ^([0-9]+)[Gg]$ ]]; then
    echo $(( 10#${BASH_REMATCH[1]} * 1024 ))
  elif [[ "$spec" =~ ^([0-9]+)[Mm]?$ ]]; then
    echo $(( 10#${BASH_REMATCH[1]} ))
  else
    die "Invalid swap size '${spec}'. Use values like auto, 512M, 1G, 2G, or 0."
  fi
}

configure_swap() {
  local spec_lower="${SWAP_SIZE,,}"
  if [[ "$spec_lower" == "0" || "$spec_lower" == "off" || "$spec_lower" == "none" ]]; then
    SWAP_SUMMARY="disabled"
    return 0
  fi

  if [[ -n "$(swapon --noheadings --raw 2>/dev/null || true)" ]]; then
    log "Swap is already active; skipping swap creation"
    SWAP_SUMMARY="existing swap kept"
    return 0
  fi

  if [[ -e /swapfile ]]; then
    warn "/swapfile already exists but is not active; skipping to avoid overwriting."
    SWAP_SUMMARY="skipped (/swapfile exists)"
    return 0
  fi

  local avail_mb
  avail_mb="$(df -Pm / | awk 'NR==2 {print $4}')"
  local swap_mb=0

  if [[ "$spec_lower" == "auto" ]]; then
    local mem_mb
    mem_mb="$(awk '/^MemTotal:/ { printf "%d\n", $2 / 1024 }' /proc/meminfo)"
    if (( mem_mb > 2048 )); then
      log "System memory is ${mem_mb}MB (> 2GB); skipping automatic swap creation"
      SWAP_SUMMARY="skipped (auto, RAM > 2GB)"
      return 0
    fi

    if (( avail_mb >= 6144 )); then
      swap_mb=2048
    elif (( avail_mb >= 3072 )); then
      swap_mb=1024
    else
      warn "Not enough free disk space on / (${avail_mb}MB) for automatic swap; skipping."
      SWAP_SUMMARY="skipped (low disk space)"
      return 0
    fi
  else
    swap_mb="$(parse_swap_mb "$SWAP_SIZE")"
    if (( swap_mb <= 0 )); then
      SWAP_SUMMARY="disabled"
      return 0
    fi
    if (( avail_mb < swap_mb + 1024 )); then
      warn "Not enough free disk space on / (${avail_mb}MB) for ${swap_mb}MB swap; skipping."
      SWAP_SUMMARY="skipped (low disk space)"
      return 0
    fi
  fi

  log "Creating ${swap_mb}MB swap file at /swapfile"
  if ! fallocate -l "${swap_mb}M" /swapfile 2>/dev/null; then
    rm -f /swapfile
    dd if=/dev/zero of=/swapfile bs=1M count="$swap_mb" status=none
  fi
  chmod 0600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile

  if ! grep -Eq '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab; then
    printf '%s\n' '/swapfile none swap sw 0 0' >> /etc/fstab
  fi

  install -d -m 0755 /etc/sysctl.d
  cat > /etc/sysctl.d/99-vps-init-swap.conf <<'EOF'
vm.swappiness = 10
EOF
  sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
  SWAP_SUMMARY="${swap_mb}MB at /swapfile (swappiness=10)"
}

configure_journald() {
  local size_lower="${JOURNAL_MAX_USE,,}"
  if [[ "$size_lower" == "0" || "$size_lower" == "off" || "$size_lower" == "none" ]]; then
    JOURNAL_SUMMARY="disabled"
    return 0
  fi

  log "Limiting systemd-journald disk usage to ${JOURNAL_MAX_USE}"
  install -d -m 0755 /etc/systemd/journald.conf.d
  cat > /etc/systemd/journald.conf.d/99-vps-init.conf <<EOF
[Journal]
SystemMaxUse=${JOURNAL_MAX_USE}
EOF
  systemctl restart systemd-journald >/dev/null 2>&1 || true
  JOURNAL_SUMMARY="SystemMaxUse=${JOURNAL_MAX_USE}"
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

strip_unmanaged_sshd_ports() {
  local file="$1"
  [[ -f "$file" ]] || return 0

  if ! awk '
    /^# BEGIN vps-init-managed$/ { in_block = 1; next }
    /^# END vps-init-managed$/ { in_block = 0; next }
    !in_block && /^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]]+/ { found = 1; exit 0 }
    END { exit(found ? 0 : 1) }
  ' "$file"; then
    return 0
  fi

  backup_file "$file"
  local tmp_config
  tmp_config="$(mktemp)"
  awk '
    /^# BEGIN vps-init-managed$/ { in_block = 1; print; next }
    /^# END vps-init-managed$/ { in_block = 0; print; next }
    !in_block && /^[[:space:]]*[Pp][Oo][Rr][Tt][[:space:]]+/ {
      print "# disabled by vps-init: " $0
      next
    }
    { print }
  ' "$file" > "$tmp_config"
  install -m 0644 -o root -g root "$tmp_config" "$file"
  rm -f "$tmp_config"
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

sshd_effective_ports() {
  local sshd_bin="$1"
  local sshd_config="$2"

  "$sshd_bin" -T -f "$sshd_config" | awk '$1 == "port" { print $2 }' | sort -u
}

sshd_dropin_is_effective() {
  local sshd_bin="$1"
  local sshd_config="$2"
  local effective_ports
  local effective_password
  local effective_kbd

  effective_ports="$(sshd_effective_ports "$sshd_bin" "$sshd_config" || true)"
  effective_password="$(sshd_effective_value passwordauthentication "$sshd_bin" "$sshd_config" || true)"
  effective_kbd="$(sshd_effective_value kbdinteractiveauthentication "$sshd_bin" "$sshd_config" || true)"

  [[ "$effective_ports" == "$SSH_PORT" && "$effective_password" == "no" && "$effective_kbd" == "no" ]]
}

configure_sshd() {
  local sshd_config="/etc/ssh/sshd_config"
  local dropin="/etc/ssh/sshd_config.d/00-vps-init.conf"
  local sshd_bin
  local extra_conf

  log "Configuring OpenSSH"
  ensure_sshd_include
  strip_unmanaged_sshd_ports "$sshd_config"
  shopt -s nullglob
  for extra_conf in /etc/ssh/sshd_config.d/*.conf; do
    [[ "$extra_conf" == "$dropin" ]] && continue
    strip_unmanaged_sshd_ports "$extra_conf"
  done
  shopt -u nullglob

  backup_file "$dropin"

  {
    cat <<'EOF'
# Managed by default.sh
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

verify_ssh_listening() {
  if ! command -v ss >/dev/null 2>&1; then
    warn "ss command not available; skipping SSH listening port verification."
    return 0
  fi

  local attempt
  for attempt in 1 2 3 4 5; do
    if ss -tlnH | awk '{print $4}' | grep -Eq "(^|:)${SSH_PORT}$"; then
      log "Verified SSH is listening on port ${SSH_PORT}"
      return 0
    fi
    sleep 0.5
  done

  die "SSH does not appear to be listening on port ${SSH_PORT}; aborting before enabling UFW to prevent lockout."
}

restart_ssh() {
  log "Enabling and reloading SSH service"
  systemctl enable ssh >/dev/null 2>&1 || true
  systemctl reload ssh || systemctl restart ssh
  verify_ssh_listening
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

configure_fail2ban() {
  [[ "$ENABLE_FAIL2BAN" == "1" ]] || return 0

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
  local fail2ban_status="disabled"
  if [[ "$ENABLE_FAIL2BAN" == "1" ]]; then
    fail2ban_status="enabled for sshd with systemd backend"
  fi

  cat <<EOF

${GREEN}VPS initialization complete.${NC}

Summary:
  SSH port:        ${SSH_PORT}
  SSH login:       root key login enabled, password login disabled
  Timezone:        ${TIMEZONE} (NTP via systemd-timesyncd)
  Swap:            ${SWAP_SUMMARY}
  Journald:        ${JOURNAL_SUMMARY}
  Firewall:        UFW enabled; allowed ${SSH_PORT}/tcp, 80/tcp, 443/tcp
  Fail2Ban:        ${fail2ban_status}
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
  configure_swap
  configure_journald
  install_root_ssh_key
  configure_auto_updates
  configure_bbr
  configure_sshd
  restart_ssh
  configure_ufw
  configure_fail2ban
  cleanup_packages
  print_summary
}

main "$@"
