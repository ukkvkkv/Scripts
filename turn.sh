#!/usr/bin/env bash
set -Eeuo pipefail

TURN_VERSION=srtp-build526
TURN_PORT=${TURN_PORT:-56000}
WG_PORT=${WG_PORT:-51820}
WG_SUBNET=10.66.66
WG_MTU=1280
NUM_CONNS=${NUM_CONNS:-30}
DNS_SERVERS=${DNS_SERVERS:-"1.1.1.1, 8.8.8.8"}
WG_DIR=/etc/wireguard
WG_CONF=${WG_DIR}/wg0.conf
META_FILE=${WG_DIR}/vk-turn.meta
SERVICE_FILE=/etc/systemd/system/vk-turn-proxy.service
BIN_PATH=/usr/local/bin/vk-turn-server

validate_vk_link() {
  local line
  local found=0
  local pat='^https://((www\.|m\.)?(vk\.(com|ru)/call/join/|vk\.me/join/)|calls\.myteam\.mail\.ru/join/)[A-Za-z0-9_-]{16,128}$'
  while IFS= read -r line; do
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line ]] && continue
    found=1
    [[ $line =~ $pat ]] || return 1
  done <<< "$1"
  (( found == 1 ))
}

prompt_clients_count() {
  if [[ -z ${CLIENTS:-} ]]; then
    read -rp "Сколько клиентов создать [1]: " CLIENTS
    CLIENTS=${CLIENTS:-1}
  fi
  if [[ ! $CLIENTS =~ ^[1-9][0-9]*$ ]]; then
    echo "Некорректное количество клиентов: $CLIENTS" >&2
    exit 1
  fi
}

detect_ext_if() {
  ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
}

detect_bind_ip() {
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}'
}

detect_public_ip() {
  local ip
  ip=$(curl -4fsS -m 5 https://api.ipify.org 2>/dev/null || true)
  if [[ -n $ip ]]; then
    printf '%s\n' "$ip"
  else
    detect_bind_ip
  fi
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armhf) echo "arm" ;;
    i386|i686) echo "386" ;;
    *) echo "Неподдерживаемая архитектура: $(uname -m)" >&2; exit 1 ;;
  esac
}

save_meta() {
  umask 077
  {
    printf 'PUBLIC_IP=%q\n' "$PUBLIC_IP"
    printf 'TURN_PORT=%q\n' "$TURN_PORT"
    printf 'SERVER_NAME=%q\n' "$SERVER_NAME"
    printf 'DNS_SERVERS=%q\n' "$DNS_SERVERS"
    printf 'NUM_CONNS=%q\n' "$NUM_CONNS"
    printf 'VK_LINK=%q\n' "${VK_LINK:-}"
  } > "$META_FILE"
  chmod 600 "$META_FILE"
}

next_client_octet() {
  python3 - "$WG_CONF" "$WG_SUBNET" <<'PY'
import re, sys
conf_path, subnet = sys.argv[1], sys.argv[2]
with open(conf_path, "r", encoding="utf-8") as f:
    text = f.read()
used = {int(m.group(1)) for m in re.finditer(rf"AllowedIPs\s*=\s*{re.escape(subnet)}\.(\d+)/32", text)}
if not used:
    print(2)
    sys.exit(0)
nxt = max(used) + 1
if nxt <= 254:
    print(nxt)
    sys.exit(0)
for cand in range(2, 255):
    if cand not in used:
        print(cand)
        sys.exit(0)
sys.exit("Нет свободных IP в подсети")
PY
}

build_vkturn_link() {
  local priv_key=$1
  local tunnel_ip=$2
  local server_pub
  server_pub=$(cat "${WG_DIR}/server.pub")
  python3 - "$priv_key" "$server_pub" "$tunnel_ip" "$PUBLIC_IP:$TURN_PORT" "${VK_LINK:-}" "$SERVER_NAME" "$DNS_SERVERS" "$NUM_CONNS" <<'PY'
import base64, json, sys
priv, pub, tunnel, peer, vk_link, name, dns, conns = sys.argv[1:9]
payload = {
    "version": 1,
    "type": "connection",
    "settings": {
        "clientID": "",
        "dnsServers": dns,
        "numConnections": int(conns),
        "obfProfile": "rtpopus",
        "peerAddress": peer,
        "peerPublicKey": pub,
        "presharedKey": "",
        "privateKey": priv,
        "serverName": name,
        "tunnelAddress": tunnel,
        "useDTLS": True,
        "useSrtp": True,
        "useUDP": False,
        "useWrap": False,
        "useWrapA": False,
        "useWrapS": False,
        "vkLink": vk_link,
        "wrapKeyHex": "",
    },
}
raw = json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
b64 = base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")
print(f"vkturnproxy://import?data={b64}")
PY
}

add_client() {
  local octet client_ip client_name client_priv client_pub link
  octet=$(next_client_octet)
  client_ip="${WG_SUBNET}.${octet}/32"
  client_name="client$((octet - 1))"
  client_priv=$(wg genkey)
  client_pub=$(printf '%s' "$client_priv" | wg pubkey)

  umask 077
  cat >> "$WG_CONF" <<EOF

# ${client_name}
[Peer]
PublicKey = ${client_pub}
AllowedIPs = ${client_ip}
EOF
  chmod 600 "$WG_CONF"

  if ip link show wg0 >/dev/null 2>&1; then
    wg syncconf wg0 <(wg-quick strip wg0)
  fi

  link=$(build_vkturn_link "$client_priv" "$client_ip")
  CREATED_CLIENTS+=("${client_name} (${client_ip})"$'\n'"${link}")
}

if [[ -n ${VK_LINK:-} ]] && ! validate_vk_link "$VK_LINK"; then
  echo "Некорректная ссылка звонка: $VK_LINK" >&2
  exit 1
fi

CREATED_CLIENTS=()

if [[ -f $WG_CONF && -f $SERVICE_FILE && -x $BIN_PATH ]]; then
  OVERRIDE_VK_LINK=${VK_LINK:-}
  OVERRIDE_SERVER_NAME=${SERVER_NAME:-}
  if [[ -f $META_FILE ]]; then
    source "$META_FILE"
  else
    PUBLIC_IP=$(detect_public_ip)
    TURN_PORT=$(grep -oE -- '-listen[[:space:]]+[^[:space:]]+' "$SERVICE_FILE" | awk -F: '{print $NF}' || echo "$TURN_PORT")
    SERVER_NAME=${OVERRIDE_SERVER_NAME:-$(hostname -s)}
    VK_LINK=""
  fi
  [[ -n $OVERRIDE_VK_LINK ]] && VK_LINK=$OVERRIDE_VK_LINK
  [[ -n $OVERRIDE_SERVER_NAME ]] && SERVER_NAME=$OVERRIDE_SERVER_NAME

  prompt_clients_count
  if [[ ! -f $META_FILE || -n $OVERRIDE_VK_LINK || -n $OVERRIDE_SERVER_NAME ]]; then
    save_meta
  fi

  for ((i = 1; i <= CLIENTS; i++)); do
    add_client
  done
  for entry in "${CREATED_CLIENTS[@]}"; do
    echo
    printf '%s\n' "$entry"
  done
  exit 0
fi

if [[ -z ${SERVER_NAME:-} ]]; then
  DEFAULT_NAME=$(hostname -s)
  read -rp "Имя сервера [${DEFAULT_NAME}]: " SERVER_NAME
  SERVER_NAME=${SERVER_NAME:-$DEFAULT_NAME}
fi
prompt_clients_count

INSTALL_LOG=$(mktemp "${TMPDIR:-/tmp}/turn-install.XXXXXXXX")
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

step "Установка пакетов и бинарника"
apt-get -o DPkg::Lock::Timeout=120 update
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y wireguard-tools curl python3 iptables
modprobe wireguard
ARCH=$(detect_arch)
curl -fsSL -o "$BIN_PATH" "https://github.com/anton48/vk-turn-proxy/releases/download/${TURN_VERSION}/server-linux-${ARCH}"
chmod +x "$BIN_PATH"

step "Настройка WireGuard и NAT"
EXT_IF=$(detect_ext_if)
BIND_IP=$(detect_bind_ip)
PUBLIC_IP=$(detect_public_ip)
[[ -n $EXT_IF && -n $PUBLIC_IP ]] || { echo "Не удалось определить сетевой интерфейс или IP"; exit 1; }
[[ -n $BIND_IP ]] || BIND_IP=0.0.0.0

umask 077
mkdir -p "$WG_DIR"
if [[ ! -f ${WG_DIR}/server.key ]]; then
  wg genkey | tee "${WG_DIR}/server.key" | wg pubkey > "${WG_DIR}/server.pub"
fi
SERVER_PRIV=$(cat "${WG_DIR}/server.key")

printf 'net.ipv4.ip_forward = 1\n' > /etc/sysctl.d/98-wireguard.conf
sysctl -q -p /etc/sysctl.d/98-wireguard.conf

cat > "$WG_CONF" <<EOF
[Interface]
Address = ${WG_SUBNET}.1/24
ListenPort = ${WG_PORT}
MTU = ${WG_MTU}
PrivateKey = ${SERVER_PRIV}
PostUp = iptables -I FORWARD 1 -i %i -j ACCEPT; iptables -I FORWARD 1 -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -A POSTROUTING -s ${WG_SUBNET}.0/24 -o ${EXT_IF} -j MASQUERADE; iptables -t mangle -A FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; iptables -t mangle -A FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT; iptables -t nat -D POSTROUTING -s ${WG_SUBNET}.0/24 -o ${EXT_IF} -j MASQUERADE; iptables -t mangle -D FORWARD -i %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu; iptables -t mangle -D FORWARD -o %i -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
EOF
chmod 600 "$WG_CONF"
save_meta

systemctl enable --now wg-quick@wg0

step "Запуск VK TURN Proxy и настройка firewall"
cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=VK TURN Proxy Server (SRTP)
After=network-online.target wg-quick@wg0.service
Wants=network-online.target wg-quick@wg0.service

[Service]
Type=simple
ExecStart=${BIN_PATH} -listen ${BIND_IP}:${TURN_PORT} -connect 127.0.0.1:${WG_PORT} -srtp
Restart=always
RestartSec=3
StandardOutput=null
StandardError=null
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now vk-turn-proxy.service
systemctl is-active --quiet vk-turn-proxy.service

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q '^Status: active'; then
  ufw allow "${TURN_PORT}/udp" comment "vk-turn-proxy"
  ufw route allow in on wg0 out on "$EXT_IF" comment "vk-turn-proxy"
fi

step "Создание клиентов"
for ((i = 1; i <= CLIENTS; i++)); do
  add_client
done

finish_step "готово"
exec 1>&3 2>&4
echo
echo "Сервер: ${PUBLIC_IP}:${TURN_PORT} (SRTP, ${NUM_CONNS} соединений)"
for entry in "${CREATED_CLIENTS[@]}"; do
  echo
  printf '%s\n' "$entry"
done
