#!/usr/bin/env bash
set -Eeuo pipefail

XRAY_VERSION=v26.12.31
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

eval "$(python3 -c '
import sys, shlex
from urllib.parse import urlparse, parse_qs, unquote
u = urlparse(sys.argv[1])
q = {k: v[0] for k, v in parse_qs(u.query).items()}
assert u.scheme == "vless" and u.username and u.hostname and q.get("security") == "reality", "bad link"
net = q.get("type", "tcp")
if net == "tcp":
    net = "raw"
v = dict(
    EXIT_UUID=u.username,
    EXIT_HOST=u.hostname,
    EXIT_PORT=u.port or 443,
    EXIT_SNI=q["sni"],
    EXIT_PBK=q["pbk"],
    EXIT_SID=q.get("sid", ""),
    EXIT_FP=q.get("fp", "chrome"),
    EXIT_NET=net,
    EXIT_FLOW=q.get("flow", ""),
    EXIT_ENC=q.get("encryption", "none"),
    EXIT_XHOST=q.get("host", q["sni"]),
    EXIT_XPATH=unquote(q.get("path", "/")),
    EXIT_XMODE=q.get("mode", "stream-one"),
)
print(" ".join("%s=%s" % (k, shlex.quote(str(x))) for k, x in v.items()))
' "$EXIT_LINK")"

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
nginx -t && systemctl restart nginx
certbot certonly --webroot -w "$ACME_DIR" -d "$DOMAIN" --agree-tos --non-interactive --keep-until-expiring --register-unsafely-without-email
mkdir -p /etc/letsencrypt/renewal-hooks/deploy
printf '#!/bin/sh\nsystemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh
chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh

cat >> "$SITE" <<EOF
server {
    listen 127.0.0.1:8443 ssl;
    http2 on;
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

step "Установка и настройка Xray"
bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install --version "$XRAY_VERSION"
UUID=$(xray uuid)
SID=$(openssl rand -hex 8)
XPATH=/$(openssl rand -hex 5)
KEYS=$(xray x25519)
PRIV=$(awk -F': ' '/^PrivateKey/{print $2}' <<<"$KEYS")
PUB=$(awk -F': ' '/^Password/{print $2}' <<<"$KEYS")

if [[ $EXIT_NET == xhttp ]]; then
  EXIT_FLOW_JSON=""
  EXIT_XHTTP_BLOCK=$',\n        "xhttpSettings": { "host": "'"${EXIT_XHOST}"'", "path": "'"${EXIT_XPATH}"'", "mode": "'"${EXIT_XMODE}"'", "extra": { "xPaddingBytes": "100-1000", "xmux": { "maxConcurrency": "4-8", "maxConnections": 0, "hMaxRequestTimes": "400-800", "hMaxReusableSecs": "1200-2400" } } }'
else
  EXIT_FLOW_VALUE=${EXIT_FLOW:-xtls-rprx-vision}
  EXIT_FLOW_JSON=", \"flow\": \"${EXIT_FLOW_VALUE}\""
  EXIT_XHTTP_BLOCK=""
fi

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
        "shortIds": ["${SID}"],
        "maxTimeDiff": 60000
      },
      "xhttpSettings": { "host": "${DOMAIN}", "path": "${XPATH}", "mode": "auto", "xPaddingBytes": "100-1000" }
    },
    "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
  }],
  "outbounds": [
    {
      "tag": "to-exit",
      "protocol": "vless",
      "settings": { "address": "${EXIT_HOST}", "port": ${EXIT_PORT}, "id": "${EXIT_UUID}", "encryption": "${EXIT_ENC}"${EXIT_FLOW_JSON} },
      "streamSettings": {
        "network": "${EXIT_NET}",
        "security": "reality",
        "realitySettings": { "serverName": "${EXIT_SNI}", "fingerprint": "${EXIT_FP}",
          "publicKey": "${EXIT_PBK}", "shortId": "${EXIT_SID}" }${EXIT_XHTTP_BLOCK}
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

mkdir -p /etc/systemd/system/xray.service.d
printf '[Service]\nStandardOutput=null\nStandardError=null\nLogLevelMax=err\n' > /etc/systemd/system/xray.service.d/nolog.conf
rm -rf /var/log/xray
xray run -test -c /usr/local/etc/xray/config.json >/dev/null
systemctl daemon-reload
systemctl enable xray
systemctl restart xray

step "Создание подписки"
IP=$(curl -4fsS https://api.ipify.org)
LINK="vless://${UUID}@${IP}:443?encryption=none&security=reality&sni=${DOMAIN}&fp=chrome&pbk=${PUB}&sid=${SID}&type=xhttp&host=${DOMAIN}&path=%2F${XPATH#/}&mode=stream-one#vless"
mkdir -p "$SUB_DIR"
printf '%s\n' "$LINK" | base64 -w0 > "$SUB_DIR/$SUB_TOKEN"

step "Настройка SSH и защиты"
SSH_PORT=${SSH_PORT:-$(shuf -i 20000-60000 -n 1)}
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
echo "SSH порт: $SSH_PORT"
echo "IPv6:     $V6_STATUS"
echo "Транспорт до exit: $EXIT_NET"
echo "Ссылка:   $LINK"
echo "Подписка: https://${DOMAIN}/${SUB_TOKEN}"
