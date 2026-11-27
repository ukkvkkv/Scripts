#!/usr/bin/env bash
# Вход цепочки: клиент → XHTTP/REALITY → entry → raw/REALITY+Vision → exit → интернет.
set -Eeuo pipefail

XRAY_VERSION=v26.3.27
SUB_TOKEN=4ab0b523673328390d57976dc5e76729
SUB_DIR=/var/www/sub
ACME_DIR=/var/www/letsencrypt
SITE=/etc/nginx/sites-available/site.conf

[[ -s /root/.ssh/authorized_keys ]] || { echo "Нет /root/.ssh/authorized_keys — вход по паролю будет отключён."; exit 1; }
[[ -n ${DOMAIN:-} ]] || read -rp "Домен: " DOMAIN
[[ -n ${EXIT_LINK:-} ]] || read -rp "Ссылка: " EXIT_LINK

INSTALL_LOG=$(mktemp "${TMPDIR:-/tmp}/entry-install.XXXXXXXX")
exec 3>&1 4>&2
SPINNER_PID=""
finish_step() {
  if [[ -n $SPINNER_PID ]]; then
    kill "$SPINNER_PID" 2>/dev/null || true
    wait "$SPINNER_PID" 2>/dev/null || true
    SPINNER_PID=""
    printf '\r%s — %s\n' "$INSTALL_STEP" "$1" >&3
  fi
}
finish_install() {
  local status=$?
  if (( status == 0 )); then
    rm -f -- "$INSTALL_LOG"
  else
    finish_step "сбой"
    printf 'Сбой на этапе «%s». Журнал: %s\n' "$INSTALL_STEP" "$INSTALL_LOG" >&4
  fi
}
step() {
  finish_step "готово"
  INSTALL_STEP=$1
  if [[ -t 3 ]]; then
    (
      while :; do
        for dots in . .. ...; do
          printf '\r%s %-3s' "$INSTALL_STEP" "$dots" >&3
          sleep 0.3
        done
      done
    ) &
    SPINNER_PID=$!
  else
    printf '%s…\n' "$INSTALL_STEP" >&3
  fi
}
INSTALL_STEP="Подготовка установки"
trap finish_install EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
exec >>"$INSTALL_LOG" 2>&1

step "Установка пакетов"
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y curl openssl certbot nginx fail2ban python3-systemd ufw jq netcat-openbsd cron
sed -i -e 's#^\s*access_log .*#access_log off;#' -e 's#^\s*error_log .*#error_log /dev/null crit;#' /etc/nginx/nginx.conf

# --- IPv6 ---
step "Проверка сети"
# Включаем до проверки: disable_ipv6=1 от прошлой установки прячет адрес.
printf '%s\n' net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 \
  net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr > /etc/sysctl.d/99-tunnel.conf
sysctl --system >/dev/null
# Рабочий v6 = глобальный адрес + дефолтный маршрут + реальный выход наружу. Одного
# маршрута мало: без связности direct ушёл бы в v6 и умер. Пара попыток — SLAAC
# после включения v6 приходит не сразу.
V6_ADDR=""
for _ in 1 2 3 4 5; do
  if ip -6 addr show scope global | grep inet6 >/dev/null && ip -6 route show default | grep . >/dev/null; then
    V6_ADDR=$(curl -6fsS -m 5 https://api6.ipify.org 2>/dev/null) && break
  fi
  sleep 2
done
HAS_V6=0; [[ -n "$V6_ADDR" ]] && HAS_V6=1
if [[ $HAS_V6 == 1 ]]; then V6_STATUS="есть, $V6_ADDR"
elif ip -6 addr show scope global | grep inet6 >/dev/null; then V6_STATUS="адрес есть, но наружу не ходит — считаю, что нет"
else V6_STATUS="нет"; fi
# Let's Encrypt предпочитает AAAA: при AAAA-записи на ноде без v6 certbot не пройдёт
if [[ $HAS_V6 == 0 ]] && python3 -c 'import socket,sys; socket.getaddrinfo(sys.argv[1], 80, socket.AF_INET6)' "$DOMAIN" 2>/dev/null; then
  finish_step "сбой"
  echo "У $DOMAIN есть AAAA-запись, а у ноды нет IPv6 — удали AAAA или почини v6." >&4; exit 1
fi
V6_LISTEN=""; [[ $HAS_V6 == 1 ]] && V6_LISTEN=$'\n    listen [::]:80;'

eval "$(python3 -c '
import sys
from urllib.parse import urlparse, parse_qs
u = urlparse(sys.argv[1]); q = {k: v[0] for k, v in parse_qs(u.query).items()}
import shlex
assert u.scheme == "vless" and u.username and u.hostname and q.get("security") == "reality", "bad link"
v = dict(EXIT_UUID=u.username, EXIT_HOST=u.hostname, EXIT_PORT=u.port or 443, EXIT_SNI=q["sni"], EXIT_PBK=q["pbk"], EXIT_SID=q.get("sid", ""))
print(" ".join("%s=%s" % (k, shlex.quote(str(x))) for k, x in v.items()))
' "$EXIT_LINK")"

# --- сертификат (webroot: nginx при продлении не гасится) ---
step "Настройка nginx и TLS"
rm -f /etc/nginx/sites-enabled/default
mkdir -p "$ACME_DIR"
cat > "$SITE" <<EOF
server {
    listen 80;${V6_LISTEN}
    server_name ${DOMAIN};
    location /.well-known/acme-challenge/ { root ${ACME_DIR}; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
ln -sf "$SITE" /etc/nginx/sites-enabled/site.conf
systemctl restart nginx
certbot certonly --webroot -w "$ACME_DIR" -d "$DOMAIN" --agree-tos --non-interactive --keep-until-expiring --register-unsafely-without-email
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh

# target REALITY (свой домен, только loopback) + подписка
cat >> "$SITE" <<EOF
server {
    listen 127.0.0.1:8443 ssl http2;
    server_name ${DOMAIN};
    ssl_certificate     /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;
    server_tokens off;
    location = /${SUB_TOKEN} {
        root ${SUB_DIR};
        default_type "text/plain; charset=utf-8";
        add_header Cache-Control "no-store" always;
    }
    location / { return 404; }
}
EOF
nginx -t && systemctl reload nginx

# --- Xray ---
step "Установка и настройка Xray"
bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install --version "$XRAY_VERSION"
UUID=$(xray uuid)
SID=$(openssl rand -hex 8)
XPATH=/$(openssl rand -hex 5)
KEYS=$(xray x25519)
PRIV=$(awk -F': ' '/^PrivateKey/{print $2}' <<<"$KEYS")
PUB=$(awk -F': ' '/^Password/{print $2}' <<<"$KEYS")

# Российское — напрямую отсюда, остальное — на exit. sniffing даёт geosite домен,
# IPIfNonMatch даёт geoip IP домена (vk.com не .ru, но IP российский).
#
# IPv6. Если v6 у ноды нет, российские v6-адреса нельзя пускать в direct — уйдут
# в никуда, поэтому весь v6 заворачивается на exit правилом ::/0. Чтобы это
# правило не утащило туда же российские домены (у ya.ru и vk.com есть AAAA),
# queryStrategy держит резолвинг для маршрутизации на v4 — тогда ::/0 совпадает
# только с голыми v6-адресами от клиента. Есть v6 — правило не нужно, geoip:ru
# покрывает и v6-диапазоны, direct ходит обеими семьями (так на Beget с 23.09.2026),
# а зарубежный v6 уходит на exit, который без своего v6 его сразу отбивает.
if [[ $HAS_V6 == 1 ]]; then
  DIRECT_STRATEGY=UseIPv4v6; QUERY_STRATEGY=UseIP; V6_RULE=""
else
  DIRECT_STRATEGY=UseIPv4; QUERY_STRATEGY=UseIPv4
  V6_RULE='{ "ip": ["::/0"], "outboundTag": "to-exit" },
      '
fi
cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": { "access": "none", "error": "none", "loglevel": "none" },
  "inbounds": [{
    "port": 443,
    "protocol": "vless",
    "settings": { "clients": [{ "id": "${UUID}" }], "decryption": "none" },
    "streamSettings": {
      "network": "xhttp",
      "security": "reality",
      "realitySettings": {
        "target": "127.0.0.1:8443",
        "serverNames": ["${DOMAIN}"],
        "privateKey": "${PRIV}",
        "shortIds": ["${SID}"]
      },
      "xhttpSettings": { "host": "${DOMAIN}", "path": "${XPATH}", "mode": "auto" }
    },
    "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
  }],
  "outbounds": [
    {
      "tag": "to-exit",
      "protocol": "vless",
      "settings": { "vnext": [{ "address": "${EXIT_HOST}", "port": ${EXIT_PORT},
        "users": [{ "id": "${EXIT_UUID}", "encryption": "none", "flow": "xtls-rprx-vision" }] }] },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": { "serverName": "${EXIT_SNI}", "fingerprint": "firefox",
          "publicKey": "${EXIT_PBK}", "shortId": "${EXIT_SID}" }
      }
    },
    { "tag": "direct", "protocol": "freedom", "settings": { "domainStrategy": "${DIRECT_STRATEGY}" } },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "dns": { "servers": ["localhost"], "queryStrategy": "${QUERY_STRATEGY}" },
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "ip": ["geoip:private"], "outboundTag": "block" },
      ${V6_RULE}{ "domain": ["geosite:category-ru"], "outboundTag": "direct" },
      { "ip": ["geoip:ru"], "outboundTag": "direct" }
    ]
  }
}
EOF

# systemd сам пишет Started/Stopped и предупреждение про nobody — глушим
mkdir -p /etc/systemd/system/xray.service.d
printf '[Service]\nStandardOutput=null\nStandardError=null\nLogLevelMax=err\n' > /etc/systemd/system/xray.service.d/nolog.conf
rm -rf /var/log/xray
xray run -test -c /usr/local/etc/xray/config.json >/dev/null
systemctl daemon-reload
systemctl enable xray
systemctl restart xray

# Порт до exit: случайный из 40000-49999 (exit.sh принимает весь диапазон), сторож раз
# в 5 мин меняет его, если перестал отвечать, и раз в 6 ч — на всякий случай.
step "Настройка exit и подписки"
cat > /usr/local/bin/exit-port.sh <<'EXIT_PORT_EOF'
#!/bin/sh
# Порт to-exit (Beget → Варшава). Варшава принимает 40000-49999 (NAT → 443).
# exit-port.sh        — сменить порт, только если текущий не отвечает (cron каждые 5 мин)
# exit-port.sh rotate — сменить порт в любом случае (cron каждые 6 ч)
# Неотвечавшие порты копятся в $DEAD («порт дата») и больше не выбираются.
CFG=/usr/local/etc/xray/config.json
HOST=$(jq -r '.outbounds[]|select(.tag=="to-exit").settings.vnext[0].address' "$CFG")
DEAD=/var/lib/exit-port/dead
NEW=/usr/local/etc/xray/to-exit.new.json  # xray -test берёт формат по расширению
exec 9>/run/exit-port.lock; flock -n 9 || exit 0
log() { logger -t exit-port "$*"; echo "$*"; }
alive() { nc -z -w5 "$HOST" "$1" 2>/dev/null; }
mkdir -p "${DEAD%/*}"; touch "$DEAD"
bad=""

cur=$(jq '.outbounds[]|select(.tag=="to-exit").settings.vnext[0].port' "$CFG")
if [ "$1" != rotate ]; then
  # два промаха подряд, чтобы не дёргаться от разовой потери
  alive "$cur" && exit 0; sleep 10; alive "$cur" && exit 0
  log "port $cur не отвечает"; bad="$cur"
fi

for i in $(seq 20); do
  p=$(shuf -i 40000-49999 -n 1)
  [ "$p" = "$cur" ] && continue
  grep -q "^$p " "$DEAD" && continue
  alive "$p" || { bad="$bad $p"; continue; }
  # в мёртвые пишем только когда нашёлся живой порт — иначе это лежит сама Варшава
  for b in $bad; do echo "$b $(date +%F)" >> "$DEAD"; done
  jq --argjson p "$p" '(.outbounds[]|select(.tag=="to-exit").settings.vnext[0].port)=$p' "$CFG" > "$NEW" &&
    xray run -test -config "$NEW" >/dev/null && chown --reference="$CFG" "$NEW" && chmod --reference="$CFG" "$NEW" && mv "$NEW" "$CFG" && systemctl restart xray &&
    { log "port $cur -> $p${1:+ ($1)}${bad:+, в мёртвые:$bad}"; exit 0; }
  rm -f "$NEW"; log "не удалось записать конфиг"; exit 1
done
log "ни один порт не ответил, оставляю $cur"; exit 1
EXIT_PORT_EOF
chmod 755 /usr/local/bin/exit-port.sh
rm -f /var/lib/exit-port/dead   # список мёртвых портов от старого выхода не годится
printf '*/5 * * * * root /usr/local/bin/exit-port.sh >/dev/null\n0 */6 * * * root /usr/local/bin/exit-port.sh rotate >/dev/null\n' > /etc/cron.d/exit-port
EXIT_PORT_WARNING=""
/usr/local/bin/exit-port.sh rotate || EXIT_PORT_WARNING="ВНИМАНИЕ: exit не ответил ни на одном порту 40000-49999 — to-exit остался на ${EXIT_PORT}"

# В ссылке IP, а не домен: клиенту не нужен DNS (и не мешает закешированный старый адрес)
IP=$(curl -4fsS https://api.ipify.org)
LINK="vless://${UUID}@${IP}:443?encryption=none&security=reality&sni=${DOMAIN}&fp=firefox&pbk=${PUB}&sid=${SID}&type=xhttp&host=${DOMAIN}&path=%2F${XPATH#/}&mode=auto#vless"
mkdir -p "$SUB_DIR"
printf '%s\n' "$LINK" | base64 -w0 > "$SUB_DIR/$SUB_TOKEN"
if [[ -n "$EXIT_PORT_WARNING" ]]; then
  finish_step "с предупреждением"
  printf '%s\n' "$EXIT_PORT_WARNING" >&4
fi

# --- система ---
step "Настройка SSH и защиты"
# SSH: drop-in с 00-, т.к. в sshd побеждает первое значение, а 50-cloud-init.conf
# включает пароль. Port накапливается — из основного конфига его убираем.
SSH_PORT=$(shuf -i 20000-60000 -n 1)
sed -i '/^\s*#\?\s*Port\s/d' /etc/ssh/sshd_config
printf 'Port %s\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin prohibit-password\n' \
  "$SSH_PORT" > /etc/ssh/sshd_config.d/00-hardening.conf
mkdir -p /run/sshd && sshd -t
# Ubuntu 24.04: ssh.socket держит порт 22 и игнорирует Port
systemctl disable --now ssh.socket 2>/dev/null || true
systemctl enable ssh 2>/dev/null || true
systemctl restart ssh

printf '[sshd]\nenabled = true\nport = %s\nbackend = systemd\n' "$SSH_PORT" > /etc/fail2ban/jail.d/sshd.conf
systemctl restart fail2ban

sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw   # иначе ufw не открывает порты по v6
ufw --force reset >/dev/null
ufw default deny incoming
ufw allow "$SSH_PORT/tcp"
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable

finish_step "готово"
exec 1>&3 2>&4
echo
echo "SSH порт: $SSH_PORT"
echo "IPv6:     $V6_STATUS"
echo "Ссылка:   $LINK"
echo "Подписка: https://${DOMAIN}/${SUB_TOKEN}"
