#!/usr/bin/env bash
# Первичная подготовка чистого сервера Ubuntu 24.04 (запускается один раз под root).
#   - Docker Engine + compose plugin из официального репозитория Docker
#   - swap 2 ГБ (запас памяти на сборку образов)
#   - модуль br_netfilter: чтобы трафик МЕЖДУ контейнерами проходил через iptables (этап 4)
#   - ufw: снаружи открыт только 22 (с ограничением частоты), 80 и 443
#   - ssh: вход только по ключу
set -euo pipefail

echo "==> Пакеты"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q ca-certificates curl python3 gnupg conntrack ufw jq openssl unattended-upgrades

echo "==> Автоматическая установка обновлений безопасности"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true

echo "==> Docker"
if ! command -v docker >/dev/null; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -q
  apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
# Ротация логов контейнеров по умолчанию (защита от переполнения диска логами)
cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" },
  "live-restore": true
}
EOF
systemctl restart docker

echo "==> Swap"
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi
sysctl -w vm.swappiness=10 >/dev/null

echo "==> br_netfilter (фильтрация трафика внутри docker-мостов)"
echo br_netfilter > /etc/modules-load.d/br_netfilter.conf
modprobe br_netfilter
cat > /etc/sysctl.d/90-hlsec.conf <<'EOF'
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
vm.swappiness = 10
# Базовое усиление сетевого стека
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
# Больше очереди входящих соединений — для нагрузки
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 4096
# IPv6 не используется (у домена только A-запись) — отключаем на внешних интерфейсах:
# меньше поверхность атаки. На loopback оставляем: системные службы ожидают ::1
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 0
EOF
sysctl --system >/dev/null

echo "==> Хостовой firewall (ufw)"
ufw --force reset >/dev/null
ufw default deny incoming
ufw default allow outgoing
ufw limit 22/tcp comment 'ssh (key only, rate limited)'   # limit: не больше 6 подключений за 30 с с одного IP
ufw allow 80/tcp comment 'http -> redirect to https'
ufw allow 443/tcp comment 'https'
ufw --force enable

echo "==> SSH: только ключи"
cat > /etc/ssh/sshd_config.d/00-hardening.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
PermitEmptyPasswords no
MaxAuthTries 3
X11Forwarding no
EOF
sshd -t && systemctl reload ssh

echo "==> Готово"
systemctl restart docker   # docker заново вставит свои цепочки поверх правил ufw
docker --version
docker compose version
