#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

CONFIG="/usr/local/etc/xray/config.json"
OUTPUT_DIR="/root/xray-clients"

if [[ $EUID -ne 0 ]]; then
    echo "Run with: sudo bash add-xray-user.sh"
    exit 1
fi

if [[ ! -f "$CONFIG" ]]; then
    echo "[ERROR] Xray configuration not found."
    exit 1
fi

# Check dependencies

if ! command -v python3 >/dev/null; then
    echo "[ERROR] Python3 is required."
    exit 1
fi

echo "=================================="
echo "       Xray Add New User"
echo "=================================="

# Get user name

read -rp "Enter new username: " USERNAME

if [[ ! "$USERNAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
    echo "[ERROR] Invalid username."
    exit 1
fi

# Find an existing connection link

BASE_FILE=$(find "$OUTPUT_DIR" \
    -maxdepth 1 -type f -name '*.txt' \
    ! -name '*-details.txt' \
    -print -quit 2>/dev/null || true)

if [[ -z "$BASE_FILE" ]]; then
    echo "[ERROR] Existing VLESS link not found."
    exit 1
fi

# Generate UUID

UUID=$(xray uuid)

echo "[OK] New UUID generated."

# Create temporary configuration

TEMP_CONFIG=$(mktemp --suffix=.json)
TEMP_LINK=$(mktemp)

trap 'rm -f "$TEMP_CONFIG" "$TEMP_LINK"' EXIT

# Add user and generate connection link

python3 - "$CONFIG" "$TEMP_CONFIG" \
    "$BASE_FILE" "$TEMP_LINK" \
    "$USERNAME" "$UUID" <<'PYTHON'
import json
import sys
from urllib.parse import urlsplit, urlunsplit

config, output, base, link_file, username, uuid = sys.argv[1:]

with open(config) as f:
    data = json.load(f)

inbound = next(
    (
        i for i in data["inbounds"]
        if i.get("protocol") == "vless"
        and i.get("streamSettings", {}).get("security") == "reality"
    ),
    None
)

if inbound is None:
    sys.exit("[ERROR] VLESS REALITY inbound not found.")

clients = inbound["settings"]["clients"]

if any(c.get("email") == username for c in clients):
    sys.exit("[ERROR] Username already exists.")

clients.append({
    "id": uuid,
    "email": username,
    "flow": "xtls-rprx-vision"
})

with open(base) as f:
    old_link = urlsplit(f.read().strip())

if old_link.scheme != "vless" or "@" not in old_link.netloc:
    sys.exit("[ERROR] Existing VLESS link is invalid.")

new_link = urlunsplit((
    old_link.scheme,
    uuid + "@" + old_link.netloc.split("@", 1)[1],
    old_link.path,
    old_link.query,
    username
))

with open(output, "w") as f:
    json.dump(data, f, indent=2)

with open(link_file, "w") as f:
    f.write(new_link)

print("[OK] User added to temporary configuration.")
PYTHON

# Validate configuration

xray run -test -config "$TEMP_CONFIG"

# Backup existing configuration

BACKUP="${CONFIG}.backup.$(date +%Y%m%d-%H%M%S)"

cp -p "$CONFIG" "$BACKUP"

echo "[OK] Backup saved: $BACKUP"

# Apply configuration and preserve permissions

cat "$TEMP_CONFIG" > "$CONFIG"

# Restart Xray with rollback on failure

if ! systemctl restart xray || \
   ! systemctl is-active --quiet xray; then

    echo "[ERROR] Restart failed. Restoring backup."

    cp -p "$BACKUP" "$CONFIG"
    systemctl restart xray
    exit 1
fi

echo "[OK] Xray restarted successfully."

# Save connection link

mkdir -p "$OUTPUT_DIR"
chmod 700 "$OUTPUT_DIR"

VLESS_LINK=$(cat "$TEMP_LINK")

printf '%s\n' "$VLESS_LINK" \
    > "$OUTPUT_DIR/$USERNAME.txt"

chmod 600 "$OUTPUT_DIR/$USERNAME.txt"

echo
echo "=================================="
echo "     USER CREATED SUCCESSFULLY"
echo "=================================="
echo
echo "Username: $USERNAME"
echo "UUID: $UUID"
echo
echo "VLESS connection link:"
echo "$VLESS_LINK"
echo

# Generate QR code if available

if command -v qrencode >/dev/null; then

    qrencode -t ansiutf8 "$VLESS_LINK"

    qrencode -s 8 \
        -o "$OUTPUT_DIR/$USERNAME.png" \
        "$VLESS_LINK"

    echo "QR code: $OUTPUT_DIR/$USERNAME.png"

else

    echo "[INFO] qrencode unavailable. Skipping QR code."

fi

echo "Link: $OUTPUT_DIR/$USERNAME.txt"
echo
echo "[OK] Existing users preserved."
echo "[OK] New user is ready to connect."