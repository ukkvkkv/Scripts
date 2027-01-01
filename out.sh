#!/usr/bin/env bash
set -Eeuo pipefail

XRAY_VERSION=v26.12.31
ACME_DIR=/var/www/letsencrypt
SITE=/etc/nginx/sites-available/site.conf

[[ -s /root/.ssh/authorized_keys ]] || { echo "Нет /root/.ssh/authorized_keys — вход по паролю будет отключён."; exit 1; }
[[ -n ${DOMAIN:-} ]] || read -rp "Домен: " DOMAIN

if [[ -z ${TRANSPORT:-} ]]; then
  echo "1) xhttp"
  echo "2) xtls-rprx-vision"
  read -rp "Транспорт [1]: " TRANSPORT_CHOICE
  case "$TRANSPORT_CHOICE" in
    ""|1|xhttp) TRANSPORT=xhttp ;;
    2|vision|xtls-rprx-vision) TRANSPORT=vision ;;
    *) echo "Неизвестный транспорт: $TRANSPORT_CHOICE"; exit 1 ;;
  esac
else
  case "$TRANSPORT" in
    xhttp) ;;
    vision|xtls-rprx-vision) TRANSPORT=vision ;;
    *) echo "Неизвестный транспорт: $TRANSPORT"; exit 1 ;;
  esac
fi

INSTALL_LOG=$(mktemp "${TMPDIR:-/tmp}/exit-install.XXXXXXXX")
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
apt-get -o DPkg::Lock::Timeout=120 update
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y curl openssl certbot nginx fail2ban python3-systemd ufw systemd-timesyncd
systemctl enable --now systemd-timesyncd 2>/dev/null || true
sed -i -e 's#^\s*access_log .*#access_log off;#' -e 's#^\s*error_log .*#error_log /dev/null crit;#' /etc/nginx/nginx.conf

step "Проверка сети"
printf '%s\n' net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 \
  net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr > /etc/sysctl.d/99-tunnel.conf
sysctl --system >/dev/null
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
if [[ $HAS_V6 == 0 ]] && python3 -c 'import socket,sys; socket.getaddrinfo(sys.argv[1], 80, socket.AF_INET6)' "$DOMAIN" 2>/dev/null; then
  finish_step "сбой"
  echo "У $DOMAIN есть AAAA-запись, а у ноды нет IPv6 — удали AAAA или почини v6." >&4; exit 1
fi
V6_LISTEN=""; [[ $HAS_V6 == 1 ]] && V6_LISTEN=$'\n    listen [::]:80;'

step "Настройка nginx и TLS"
rm -f /etc/nginx/sites-enabled/default
for conf in /etc/nginx/sites-enabled/*; do
  [[ -f "$conf" ]] || continue
  [[ "$(basename "$conf")" == "site.conf" ]] && continue
  if grep -qE 'listen\s+(\[::\]:)?443\b' "$conf"; then
    target_conf=$(readlink -f "$conf")
    sed -i -E \
      -e '/^\s*listen\s+\[::\]:443\b/d' \
      -e 's/^(\s*)listen\s+443\s+ssl(\s+http2)?\s*;/\1listen 127.0.0.1:8443 ssl;/' \
      "$target_conf"
  fi
done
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
nginx -t && systemctl restart nginx
certbot certonly --webroot -w "$ACME_DIR" -d "$DOMAIN" --agree-tos --non-interactive --keep-until-expiring --register-unsafely-without-email
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh

mkdir -p /var/www/html
cat > /var/www/html/index.html <<'EOF'
<!doctype html>
<html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow"><title>Сайт в разработке</title>
<style>html,body{height:100%;margin:0}body{display:flex;align-items:center;justify-content:center;font:16px/1.6 -apple-system,"Segoe UI",Roboto,Arial,sans-serif;color:#333;background:#fafafa}h1{font-size:22px;font-weight:600;margin:0 0 8px}p{margin:0;color:#666}</style>
</head><body><main style="text-align:center"><h1>Сайт в разработке</h1><p>Страница появится позже.</p></main></body></html>
EOF
cat >> "$SITE" <<EOF
server {
    listen 127.0.0.1:8443 ssl;
    http2 on;
    server_name ${DOMAIN};
    ssl_certificate     /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;
    server_tokens off;
    root /var/www/html;
}
EOF
nginx -t && systemctl reload nginx

step "Установка и настройка Xray"
bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install --version "$XRAY_VERSION"
UUID=$(xray uuid)
SID=$(openssl rand -hex 8)
KEYS=$(xray x25519)
PRIV=$(awk -F': ' '/^PrivateKey/{print $2}' <<<"$KEYS")
PUB=$(awk -F': ' '/^Password/{print $2}' <<<"$KEYS")

if [[ $TRANSPORT == xhttp ]]; then
  XPATH=/$(openssl rand -hex 5)
  CLIENT_JSON="\"id\": \"${UUID}\", \"email\": \"entry-relay\""
  STREAM_NETWORK="xhttp"
  XHTTP_BLOCK=$',\n      "xhttpSettings": { "host": "'"${DOMAIN}"'", "path": "'"${XPATH}"'", "mode": "auto", "xPaddingBytes": "100-1000" }'
  LINK="vless://${UUID}@${DOMAIN}:443?encryption=none&security=reality&sni=${DOMAIN}&fp=chrome&pbk=${PUB}&sid=${SID}&type=xhttp&host=${DOMAIN}&path=%2F${XPATH#/}&mode=stream-one#exit-relay"
else
  CLIENT_JSON="\"id\": \"${UUID}\", \"email\": \"entry-relay\", \"flow\": \"xtls-rprx-vision\""
  STREAM_NETWORK="raw"
  XHTTP_BLOCK=""
  LINK="vless://${UUID}@${DOMAIN}:443?encryption=none&type=tcp&security=reality&sni=${DOMAIN}&fp=chrome&pbk=${PUB}&sid=${SID}&flow=xtls-rprx-vision#exit-relay"
fi

if [[ $HAS_V6 == 1 ]]; then
  DIRECT_STRATEGY=UseIPv4v6; V6_RULE=""
else
  DIRECT_STRATEGY=UseIPv4; V6_RULE='{ "ip": ["::/0"], "outboundTag": "block" },
      '
fi
cat > /usr/local/etc/xray/config.json <<EOF
{
  "log": { "access": "none", "error": "none", "loglevel": "none" },
  "inbounds": [{
    "port": 443,
    "protocol": "vless",
    "settings": {
      "clients": [{ ${CLIENT_JSON} }],
      "decryption": "none"
    },
    "streamSettings": {
      "network": "${STREAM_NETWORK}",
      "security": "reality",
      "realitySettings": {
        "target": "127.0.0.1:8443",
        "serverNames": ["${DOMAIN}"],
        "privateKey": "${PRIV}",
        "shortIds": ["${SID}"],
        "maxTimeDiff": 60000
      }${XHTTP_BLOCK}
    },
    "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"], "routeOnly": true }
  }],
  "outbounds": [
    { "tag": "direct", "protocol": "freedom", "settings": { "domainStrategy": "${DIRECT_STRATEGY}" } },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      { "domain": ["regexp:(?i)(^|[.])(ru|su|рф|ру|xn--p1ai|xn--p1ag)[.]?$"], "outboundTag": "block" },
      ${V6_RULE}{ "ip": ["geoip:private"], "outboundTag": "block" }
    ]
  }
}
EOF

mkdir -p /etc/systemd/system/xray.service.d
printf '[Service]\nStandardOutput=null\nStandardError=null\nLogLevelMax=err\n' > /etc/systemd/system/xray.service.d/nolog.conf
rm -rf /var/log/xray
xray run -test -c /usr/local/etc/xray/config.json >/dev/null
systemctl daemon-reload
systemctl enable xray
systemctl restart xray

step "Настройка SSH и защиты"
SSH_PORT=${SSH_PORT:-$(shuf -i 20000-39999 -n 1)}
sed -i '/^\s*#\?\s*Port\s/d' /etc/ssh/sshd_config
printf 'Port %s\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin prohibit-password\nMaxAuthTries 3\n' \
  "$SSH_PORT" > /etc/ssh/sshd_config.d/00-hardening.conf
mkdir -p /run/sshd && sshd -t
systemctl disable --now ssh.socket 2>/dev/null || true
systemctl enable ssh 2>/dev/null || true
systemctl restart ssh

sed -i 's/^IPV6=.*/IPV6=yes/' /etc/default/ufw
ufw --force reset >/dev/null
ufw default deny incoming
ufw default allow outgoing
ufw allow "$SSH_PORT/tcp"
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable

printf '[sshd]\nenabled = true\nport = %s\nbackend = systemd\nmaxretry = 3\nfindtime = 10m\nbantime = 1h\nbanaction = ufw\n' \
  "$SSH_PORT" > /etc/fail2ban/jail.d/sshd.conf
systemctl enable --now fail2ban
systemctl restart fail2ban

finish_step "готово"
exec 1>&3 2>&4
echo
echo "SSH порт:  $SSH_PORT"
echo "IPv6:      $V6_STATUS"
echo "Транспорт: $TRANSPORT"
echo ""
echo "$LINK"
