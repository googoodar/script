#!/usr/bin/env bash
set -Eeuo pipefail

# ==================================================

# Debian / Ubuntu VPS 初始化脚本

# 功能：

# - 修改 SSH 默认 22 端口，默认新端口 45678

# - 设置时区 Asia/Shanghai

# - 更新系统

# - 安装 curl, wget, ufw, fail2ban

# - 开启 BBR

# - 写入 SSH 公钥

# - 禁用密码登录

# - 启动 UFW，放行 SSH / 80 / 443

# - 启动 Fail2Ban SSH 防爆破

# ==================================================

MY_SSH_KEY="ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDL/1jPyO2541/jQke/iO0CfGHjToPWxsmOIIWse3ExROv5ijRyux9RWncVvgp7vsYiUJ/qBNarUdzDuWGkIX+lXNvC/h6JSvkxYsP5ipC4maf64P3UMRpcWSBfCDNEq3LuL9gnRNhV9lFDyWRcG2TdzHFXtYSf1+jmKgvCR0X+WreH2ruTMez1ac59qDFQ+s65QfqkRza6/vkBAlNprZzTrkByS5vkS2EqN7IZccKsx2f+LJqxJmuBGLT9ed1wBGNcBiybBW/61hiNhF6M6v5DnyG3WtNxxID2DAOlWk0ujdYEMm3Dp4bkm0hq3waV/SEBrGWDtTl3rnETWSiiFZTx ssh-key-2025-08-17"

DEFAULT_SSH_PORT="45678"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

info() {
echo -e "${GREEN}$1${NC}"
}

warn() {
echo -e "${YELLOW}$1${NC}"
}

die() {
echo -e "${RED}错误：$1${NC}"
exit 1
}

if [ "${EUID}" -ne 0 ]; then
die "请使用 root 权限运行此脚本。"
fi

if [ ! -f /etc/os-release ]; then
die "无法识别系统。"
fi

. /etc/os-release

case "${ID}" in
debian|ubuntu)
;;
*)
die "当前系统为 ${PRETTY_NAME:-unknown}，此脚本仅建议用于 Debian / Ubuntu。"
;;
esac

clear
info "=== 开始 VPS 系统初始化：${PRETTY_NAME} ==="

# --------------------------------------------------

# 1. 输入 SSH 新端口

# --------------------------------------------------

while true; do
warn "为了安全，建议修改默认 22 端口。"
read -rp "请输入新的 SSH 端口号，留空默认 ${DEFAULT_SSH_PORT}: " SSH_PORT
SSH_PORT="${SSH_PORT:-$DEFAULT_SSH_PORT}"

```
if [[ "$SSH_PORT" =~ ^[0-9]+$ ]] \
    && [ "$SSH_PORT" -ge 1024 ] \
    && [ "$SSH_PORT" -le 65535 ] \
    && [ "$SSH_PORT" -ne 22 ] \
    && [ "$SSH_PORT" -ne 80 ] \
    && [ "$SSH_PORT" -ne 443 ]; then
    info "-> SSH 新端口：${SSH_PORT}"
    break
else
    warn "请输入 1024-65535 之间的有效端口，且不能是 22、80、443。"
fi
```

done

# --------------------------------------------------

# 2. 更新系统并安装基础软件

# --------------------------------------------------

warn "[1/7] 更新系统并安装基础软件..."

apt-get update
apt-get -y full-upgrade
apt-get install -y 
curl 
wget 
ufw 
fail2ban 
openssh-server 
ca-certificates 
tzdata

# --------------------------------------------------

# 3. 设置时区

# --------------------------------------------------

warn "[2/7] 设置时区为 Asia/Shanghai..."

if command -v timedatectl >/dev/null 2>&1; then
timedatectl set-timezone Asia/Shanghai
else
ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
echo "Asia/Shanghai" > /etc/timezone
dpkg-reconfigure -f noninteractive tzdata >/dev/null 2>&1 || true
fi

# --------------------------------------------------

# 4. 写入 SSH 公钥

# --------------------------------------------------

warn "[3/7] 写入 SSH 公钥..."

install -d -m 700 /root/.ssh
touch /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
chown -R root:root /root/.ssh

if ! grep -qxF "$MY_SSH_KEY" /root/.ssh/authorized_keys; then
echo "$MY_SSH_KEY" >> /root/.ssh/authorized_keys
fi

grep -q "ssh-key-2025-08-17" /root/.ssh/authorized_keys || die "SSH 公钥写入失败。"

info "SSH 公钥写入成功。"

# --------------------------------------------------

# 5. 开启 BBR

# --------------------------------------------------

warn "[4/7] 开启 TCP BBR..."

modprobe tcp_bbr 2>/dev/null || true

cat > /etc/sysctl.d/99-vps-bbr.conf <<EOF
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

sysctl --system >/dev/null 2>&1 || true

CURRENT_CC="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)"

if [ "$CURRENT_CC" = "bbr" ]; then
info "BBR 已开启。"
else
warn "BBR 未确认开启，可能是当前内核不支持或需要重启后生效。"
fi

# --------------------------------------------------

# 6. 配置 SSH：改端口 + 禁用密码登录

# --------------------------------------------------

warn "[5/7] 修改 SSH 配置..."

BACKUP_DIR="/root/vps-init-backup-$(date +%Y%m%d%H%M%S)"
mkdir -p "$BACKUP_DIR"

cp -a /etc/ssh/sshd_config "$BACKUP_DIR/sshd_config"

if [ -d /etc/ssh/sshd_config.d ]; then
cp -a /etc/ssh/sshd_config.d "$BACKUP_DIR/sshd_config.d"
fi

restore_ssh_config() {
warn "正在恢复 SSH 配置备份..."
cp -a "$BACKUP_DIR/sshd_config" /etc/ssh/sshd_config
if [ -d "$BACKUP_DIR/sshd_config.d" ]; then
rm -rf /etc/ssh/sshd_config.d
cp -a "$BACKUP_DIR/sshd_config.d" /etc/ssh/sshd_config.d
fi
}

SSH_CONFIG_FILES="/etc/ssh/sshd_config"

if [ -d /etc/ssh/sshd_config.d ]; then
for file in /etc/ssh/sshd_config.d/*.conf; do
[ -f "$file" ] && SSH_CONFIG_FILES="$SSH_CONFIG_FILES $file"
done
fi

for file in $SSH_CONFIG_FILES; do
sed -i '/^# BEGIN VPS_INIT_MANAGED$/,/^# END VPS_INIT_MANAGED$/d' "$file"

```
sed -i -E 's/^[[:space:]]*(Port)[[:space:]]+/# VPS_INIT disabled: &/I' "$file"
sed -i -E 's/^[[:space:]]*(PubkeyAuthentication)[[:space:]]+/# VPS_INIT disabled: &/I' "$file"
sed -i -E 's/^[[:space:]]*(PasswordAuthentication)[[:space:]]+/# VPS_INIT disabled: &/I' "$file"
sed -i -E 's/^[[:space:]]*(KbdInteractiveAuthentication)[[:space:]]+/# VPS_INIT disabled: &/I' "$file"
sed -i -E 's/^[[:space:]]*(ChallengeResponseAuthentication)[[:space:]]+/# VPS_INIT disabled: &/I' "$file"
sed -i -E 's/^[[:space:]]*(PermitEmptyPasswords)[[:space:]]+/# VPS_INIT disabled: &/I' "$file"
sed -i -E 's/^[[:space:]]*(PermitRootLogin)[[:space:]]+/# VPS_INIT disabled: &/I' "$file"
sed -i -E 's/^[[:space:]]*(AuthenticationMethods)[[:space:]]+/# VPS_INIT disabled: &/I' "$file"
```

done

cat >> /etc/ssh/sshd_config <<EOF

# BEGIN VPS_INIT_MANAGED

Port ${SSH_PORT}
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitEmptyPasswords no
PermitRootLogin prohibit-password
AuthenticationMethods publickey

# END VPS_INIT_MANAGED

EOF

SSHD_BIN="$(command -v sshd || true)"
SSHD_BIN="${SSHD_BIN:-/usr/sbin/sshd}"

if ! "$SSHD_BIN" -t; then
restore_ssh_config
die "SSH 配置校验失败，已恢复原配置。"
fi

# --------------------------------------------------

# 7. 配置 UFW 防火墙

# --------------------------------------------------

warn "[6/7] 配置 UFW 防火墙..."

ufw --force reset >/dev/null
ufw default deny incoming
ufw default allow outgoing

ufw allow "${SSH_PORT}/tcp" comment "SSH"
ufw allow 80/tcp comment "HTTP"
ufw allow 443/tcp comment "HTTPS"

ufw --force enable

# --------------------------------------------------

# 8. 配置 Fail2Ban

# --------------------------------------------------

warn "[7/7] 配置 Fail2Ban SSH 防爆破..."

mkdir -p /etc/fail2ban/jail.d

cat > /etc/fail2ban/jail.d/sshd.local <<EOF
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
bantime = 3600
findtime = 600
maxretry = 5

[sshd]
enabled = true
port = ${SSH_PORT}
filter = sshd
backend = systemd
EOF

fail2ban-client -t >/dev/null

# --------------------------------------------------

# 9. 启动 / 重启服务

# --------------------------------------------------

SSH_SERVICE=""

if systemctl list-unit-files | grep -q '^ssh.service'; then
SSH_SERVICE="ssh"
elif systemctl list-unit-files | grep -q '^sshd.service'; then
SSH_SERVICE="sshd"
fi

if [ -n "$SSH_SERVICE" ]; then
systemctl enable "$SSH_SERVICE" >/dev/null 2>&1 || true
systemctl restart "$SSH_SERVICE"
else
service ssh restart || service sshd restart
fi

systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban

apt-get -y autoremove >/dev/null 2>&1 || true

# --------------------------------------------------

# 10. 完成总结

# --------------------------------------------------

echo
info "=== VPS 初始化配置完成 ==="
echo -e "系统：${YELLOW}${PRETTY_NAME}${NC}"
echo -e "时区：${YELLOW}Asia/Shanghai${NC}"
echo -e "SSH 端口：${YELLOW}${SSH_PORT}${NC}"
echo -e "SSH 登录：${YELLOW}仅允许公钥登录，已禁用密码登录${NC}"
echo -e "UFW 放行端口：${YELLOW}${SSH_PORT}, 80, 443${NC}"
echo -e "Fail2Ban：${YELLOW}已启用 SSH 防爆破保护${NC}"
echo -e "SSH 配置备份目录：${YELLOW}${BACKUP_DIR}${NC}"

if [ -f /var/run/reboot-required ]; then
warn "检测到系统更新后建议重启 VPS。"
fi

echo
warn "重要：不要立即关闭当前 SSH 窗口。"
warn "请先打开一个新的终端测试："
echo -e "${GREEN}ssh -p ${SSH_PORT} root@你的服务器IP${NC}"
echo
info "确认新端口可以登录后，再关闭旧窗口。"
