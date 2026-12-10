#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info() {
    echo -e "${GREEN}[OK]${NC} $1"
}

step() {
    echo -e "\n${CYAN}>>> $1${NC}"
}

error() {
    echo -e "${RED}[ERROR]${NC} $1" >&2
    exit 1
}

trap 'echo "Installation failed at line $LINENO." >&2' ERR

clear

echo "========================================"
echo "   Xray VLESS + REALITY Installer"
echo "   Native installation - No Docker"
echo "========================================"

# Require root privileges
if [[ $EUID -ne 0 ]]; then
    error "Run with: sudo bash install-xray.sh"
fi

# Check operating system
if [[ ! -f /etc/os-release ]]; then
    error "Cannot detect operating system."
fi

source /etc/os-release

if [[ "$ID" != "ubuntu" && "$ID" != "debian" ]]; then
    error "This script requires Ubuntu or Debian."
fi

# --------------------------------------
# STEP 1: Install dependencies
# --------------------------------------

step "Step 1: Installing dependencies"

apt-get update
apt-get install -y curl openssl unzip qrencode ca-certificates

info "Dependencies installed."

# --------------------------------------
# STEP 2: Get user inputs
# --------------------------------------

step "Step 2: Server configuration"

DETECTED_IP=$(curl -4fsS --max-time 10 https://api.ipify.org || true)

read -rp "Server public IP or hostname [$DETECTED_IP]: " SERVER_IP
SERVER_IP=${SERVER_IP:-$DETECTED_IP}

[[ "$SERVER_IP" =~ ^[a-zA-Z0-9.-]+$ ]] ||
    error "Enter a valid IPv4 address or hostname."

read -rp "Xray TCP port [443]: " PORT
PORT=${PORT:-443}

[[ "$PORT" =~ ^[0-9]{1,5}$ ]] ||
    error "Invalid port."

PORT=$((10#$PORT))

(( PORT >= 1 && PORT <= 65535 )) ||
    error "Port must be between 1 and 65535."

read -rp "REALITY target domain [www.microsoft.com]: " SNI
SNI=${SNI:-www.microsoft.com}

[[ "$SNI" =~ ^[a-zA-Z0-9.-]+$ ]] ||
    error "Invalid target domain."

read -rp "Client name [android]: " CLIENT_NAME
CLIENT_NAME=${CLIENT_NAME:-android}

[[ "$CLIENT_NAME" =~ ^[a-zA-Z0-9_-]+$ ]] ||
    error "Use letters, numbers, underscores or hyphens."

read -rp "Add UFW firewall rule? [Y/n]: " FIREWALL
FIREWALL=${FIREWALL:-y}

CONFIG="/usr/local/etc/xray/config.json"
OUTPUT_DIR="/root/xray-clients"

# --------------------------------------
# STEP 3: Validate configuration
# --------------------------------------

step "Step 3: Checking port and REALITY target"

if [[ -n "$(ss -H -ltn "sport = :$PORT")" ]]; then
    ss -ltnp "sport = :$PORT"
    error "TCP port $PORT is already in use."
fi

info "TCP port $PORT is available."

TLS_CHECK=$(timeout 15 openssl s_client \
    -connect "$SNI:443" \
    -servername "$SNI" \
    -verify_hostname "$SNI" \
    -verify_return_error \
    -tls1_3 \
    -alpn h2 \
    </dev/null 2>&1 || true)

if echo "$TLS_CHECK" | grep -q "Verify return code: 0 (ok)" &&
   echo "$TLS_CHECK" | grep -q "ALPN protocol: h2"; then
    info "Target supports TLS 1.3 and HTTP/2."
else
    error "Target TLS validation failed. Try another domain."
fi

if [[ -f "$CONFIG" ]]; then
    echo -e "${YELLOW}Existing Xray configuration detected.${NC}"
    echo "Continuing will replace the current configuration."

    read -rp "Continue? [y/N]: " REPLACE

    if [[ ! "$REPLACE" =~ ^[Yy]$ ]]; then
        exit 0
    fi

    BACKUP="${CONFIG}.backup.$(date +%Y%m%d-%H%M%S)"
    cp -p "$CONFIG" "$BACKUP"
    info "Backup saved: $BACKUP"
fi

echo
echo "Server address : $SERVER_IP"
echo "TCP port       : $PORT"
echo "REALITY target : $SNI"
echo "Client name    : $CLIENT_NAME"
echo "Firewall       : $FIREWALL"
echo

read -rp "Proceed with installation? [Y/n]: " CONFIRM
CONFIRM=${CONFIRM:-y}

if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "Installation cancelled."
    exit 0
fi

# --------------------------------------
# STEP 4: Install Xray
# --------------------------------------

step "Step 4: Installing Xray-core"

INSTALLER=$(mktemp)
TEMP_CONFIG=""

cleanup() {
    rm -f "$INSTALLER"
    if [[ -n "$TEMP_CONFIG" ]]; then
        rm -f "$TEMP_CONFIG"
    fi
}

trap cleanup EXIT

curl -fsSL --retry 3 \
    https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh \
    -o "$INSTALLER"

echo "Official Xray installer downloaded."

read -rp "Execute official installer as root? [Y/n]: " RUN_INSTALLER
RUN_INSTALLER=${RUN_INSTALLER:-y}

if [[ ! "$RUN_INSTALLER" =~ ^[Yy]$ ]]; then
    exit 0
fi

bash "$INSTALLER" install

XRAY=$(command -v xray) ||
    error "Xray installation failed."

"$XRAY" version

info "Xray-core installed."

# --------------------------------------
# STEP 5: Generate security credentials
# --------------------------------------

step "Step 5: Generating security credentials"

UUID=$("$XRAY" uuid)
KEYS=$("$XRAY" x25519)
SHORT_ID=$(openssl rand -hex 8)

PRIVATE_KEY=$(printf '%s\n' "$KEYS" |
    awk -F ': *' 'tolower($1) ~ /private/ {print $2; exit}')

PUBLIC_KEY=$(printf '%s\n' "$KEYS" |
    awk -F ': *' 'tolower($1) ~ /public|password/ {print $2; exit}')

[[ "$PRIVATE_KEY" =~ ^[A-Za-z0-9_-]{43}$ ]] ||
    error "Could not generate a valid private key."

[[ "$PUBLIC_KEY" =~ ^[A-Za-z0-9_-]{43}$ ]] ||
    error "Could not generate a valid client key."

info "UUID generated."
info "REALITY key pair generated."
info "Short ID generated."

# --------------------------------------
# STEP 6: Generate server configuration
# --------------------------------------

step "Step 6: Creating Xray configuration"

mkdir -p "$(dirname "$CONFIG")"
TEMP_CONFIG=$(mktemp --suffix=.json)

cat > "$TEMP_CONFIG" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-reality",
      "listen": "0.0.0.0",
      "port": $PORT,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "$UUID",
            "email": "$CLIENT_NAME",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "target": "$SNI:443",
          "xver": 0,
          "serverNames": [
            "$SNI"
          ],
          "privateKey": "$PRIVATE_KEY",
          "shortIds": [
            "$SHORT_ID"
          ]
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    }
  ]
}
EOF

# Validate before replacing existing configuration

"$XRAY" run -test -config "$TEMP_CONFIG"

info "Configuration validation passed."

# Ensure the systemd service can read its configuration
SERVICE_USER=$(systemctl show xray -p User --value)
SERVICE_USER=${SERVICE_USER:-root}
SERVICE_GROUP=$(id -gn "$SERVICE_USER")

install -o root -g "$SERVICE_GROUP" -m 640 \
    "$TEMP_CONFIG" "$CONFIG"

info "Server configuration saved."

# --------------------------------------
# STEP 7: Configure firewall
# --------------------------------------

step "Step 7: Configuring firewall"

if [[ "$FIREWALL" =~ ^[Yy]$ ]]; then
    if command -v ufw >/dev/null 2>&1; then
        ufw allow "$PORT/tcp"
        info "TCP port $PORT allowed in UFW."
    else
        echo "UFW is not installed. Skipping firewall rule."
    fi
else
    echo "Firewall configuration skipped."
fi

# --------------------------------------
# STEP 8: Start Xray service
# --------------------------------------

step "Step 8: Starting Xray service"

systemctl daemon-reload
systemctl enable xray
systemctl restart xray

sleep 2

if systemctl is-active --quiet xray; then
    info "Xray service is running."
else
    journalctl -u xray -n 30 --no-pager
    error "Xray failed to start."
fi

if [[ -z "$(ss -H -ltn "sport = :$PORT")" ]]; then
    error "Xray is not listening on port $PORT."
fi

info "Xray is listening on TCP port $PORT."

# --------------------------------------
# STEP 9: Generate client connection
# --------------------------------------

step "Step 9: Generating client connection"

VLESS_LINK="vless://${UUID}@${SERVER_IP}:${PORT}?encryption=none&security=reality&type=tcp&sni=${SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&flow=xtls-rprx-vision#${CLIENT_NAME}"

mkdir -p "$OUTPUT_DIR"
chmod 700 "$OUTPUT_DIR"

printf '%s\n' "$VLESS_LINK" > "$OUTPUT_DIR/$CLIENT_NAME.txt"

qrencode -o "$OUTPUT_DIR/$CLIENT_NAME.png" \
    -s 8 "$VLESS_LINK"

cat > "$OUTPUT_DIR/$CLIENT_NAME-details.txt" <<EOF
Client name: $CLIENT_NAME
Server: $SERVER_IP
Port: $PORT
Protocol: VLESS
UUID: $UUID
Encryption: none
Flow: xtls-rprx-vision
Transport: TCP
Security: REALITY
SNI: $SNI
Fingerprint: chrome
Public key / Password: $PUBLIC_KEY
Short ID: $SHORT_ID

Connection link:
$VLESS_LINK
EOF

chmod 600 "$OUTPUT_DIR/$CLIENT_NAME"*

# --------------------------------------
# STEP 10: Display connection details
# --------------------------------------

step "Step 10: Installation results"

echo -e "${GREEN}"
echo "========================================"
echo "       INSTALLATION SUCCESSFUL"
echo "========================================"
echo -e "${NC}"

echo "Server       : $SERVER_IP"
echo "Port         : $PORT"
echo "Protocol     : VLESS"
echo "Transport    : TCP"
echo "Security     : REALITY"
echo "SNI          : $SNI"
echo "Client       : $CLIENT_NAME"
echo "UUID         : $UUID"
echo "Client key   : $PUBLIC_KEY"
echo "Short ID     : $SHORT_ID"

echo
echo "VLESS connection link:"
echo
echo "$VLESS_LINK"

echo
echo "Scan this QR code using v2rayNG:"
echo

qrencode -t ansiutf8 "$VLESS_LINK"

echo
echo "Client files saved:"
echo "$OUTPUT_DIR/$CLIENT_NAME.txt"
echo "$OUTPUT_DIR/$CLIENT_NAME.png"
echo "$OUTPUT_DIR/$CLIENT_NAME-details.txt"

echo
echo "Remember to allow TCP $PORT in your VPS provider firewall."
echo "Keep your connection link and QR code private."

echo
echo "Service status:"
systemctl status xray --no-pager -l

echo
echo "Memory usage:"
free -m

echo
echo "Installation complete."