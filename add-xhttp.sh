#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

CONFIG="/usr/local/etc/xray/config.json"
OUTPUT_DIR="/root/xray-clients"

info() {
    echo "[OK] $1"
}

error() {
    echo "[ERROR] $1" >&2
    exit 1
}

[[ $EUID -eq 0 ]] ||
    error "Run with sudo bash add-xhttp.sh"

[[ -f "$CONFIG" ]] ||
    error "Existing Xray configuration not found."

for CMD in xray python3 openssl ss; do
    command -v "$CMD" >/dev/null ||
        error "$CMD is not installed."
done

echo "======================================"
echo "   Add VLESS + REALITY + XHTTP"
echo "======================================"

# STEP 1: Get user inputs

read -rp "XHTTP TCP port [8443]: " PORT
PORT=${PORT:-8443}

[[ "$PORT" =~ ^[0-9]{1,5}$ ]] ||
    error "Invalid port."

PORT=$((10#$PORT))

(( PORT >= 1 && PORT <= 65535 )) ||
    error "Invalid port."

if [[ -n "$(ss -H -ltn "sport = :$PORT")" ]]; then
    error "Port $PORT is already in use."
fi

DEFAULT_PATH="/$(openssl rand -hex 8)"

read -rp "XHTTP path [$DEFAULT_PATH]: " XHTTP_PATH
XHTTP_PATH=${XHTTP_PATH:-$DEFAULT_PATH}

[[ "$XHTTP_PATH" =~ ^/[a-zA-Z0-9/_-]+$ ]] ||
    error "Invalid XHTTP path."

read -rp "XHTTP mode [auto]: " MODE
MODE=${MODE:-auto}

case "$MODE" in
    auto|packet-up|stream-up|stream-one)
        ;;
    *)
        error "Invalid XHTTP mode."
        ;;
esac

read -rp "Configure UFW firewall? [Y/n]: " FIREWALL
FIREWALL=${FIREWALL:-y}

# STEP 2: Create temporary files

TEMP_CONFIG=$(mktemp --suffix=.json)
TEMP_LINKS=$(mktemp)

trap 'rm -f "$TEMP_CONFIG" "$TEMP_LINKS"' EXIT

# STEP 3: Generate XHTTP configuration

python3 - "$CONFIG" "$TEMP_CONFIG" \
    "$TEMP_LINKS" "$OUTPUT_DIR" \
    "$PORT" "$XHTTP_PATH" "$MODE" <<'PYTHON'

import json
import sys
import copy
from pathlib import Path
from urllib.parse import (
    urlsplit,
    urlunsplit,
    parse_qsl,
    urlencode
)

config, output, links_file, directory, port, path, mode = sys.argv[1:]
port = int(port)

with open(config) as f:
    data = json.load(f)

inbounds = data.get("inbounds", [])

source = next(
    (
        inbound for inbound in inbounds
        if inbound.get("protocol") == "vless"
        and inbound.get("streamSettings", {}).get("security") == "reality"
        and inbound.get("streamSettings", {}).get("network") in ("raw", "tcp")
    ),
    None
)

if source is None:
    sys.exit("[ERROR] Existing RAW REALITY inbound not found.")

if any(i.get("port") == port for i in inbounds):
    sys.exit("[ERROR] Port already exists in configuration.")

tag = f"vless-reality-xhttp-{port}"

if any(i.get("tag") == tag for i in inbounds):
    sys.exit("[ERROR] XHTTP inbound already exists.")

# Clone existing inbound

new = copy.deepcopy(source)

new["tag"] = tag
new["port"] = port

settings = new["settings"]
settings.pop("fallbacks", None)

# Remove Vision flow for XHTTP

for client in settings["clients"]:
    client.pop("flow", None)

# Change transport to XHTTP

stream = new["streamSettings"]

stream.pop("rawSettings", None)
stream.pop("tcpSettings", None)

stream["network"] = "xhttp"
stream["security"] = "reality"

stream["xhttpSettings"] = {
    "path": path,
    "mode": mode
}

inbounds.append(new)

# Generate XHTTP links from existing client links

links = []

for file in Path(directory).glob("*.txt"):

    if file.name.endswith("-details.txt"):
        continue

    try:
        old = urlsplit(file.read_text().strip())

        if old.scheme != "vless":
            continue

        if old.port != source.get("port"):
            continue

        query = dict(parse_qsl(old.query))

        if query.get("security") != "reality":
            continue

        uuid = old.username
        hostname = old.hostname

        client = next(
            (c for c in settings["clients"]
             if c["id"] == uuid),
            None
        )

        if client is None or not hostname:
            continue

        name = client.get("email") or uuid

        query.pop("flow", None)
        query.pop("headerType", None)

        query["type"] = "xhttp"
        query["path"] = path
        query["mode"] = mode

        if ":" in hostname:
            hostname = f"[{hostname}]"

        new_link = urlunsplit((
            "vless",
            f"{uuid}@{hostname}:{port}",
            "",
            urlencode(query),
            f"{name}-XHTTP-{port}"
        ))

        links.append({
            "name": name,
            "link": new_link
        })

    except (ValueError, OSError):
        continue

with open(output, "w") as f:
    json.dump(data, f, indent=2)

with open(links_file, "w") as f:
    json.dump(links, f)

print("[OK] XHTTP configuration generated.")
print(f"[OK] Existing clients copied: {len(settings['clients'])}")
print(f"[OK] Connection links generated: {len(links)}")

PYTHON

# STEP 4: Validate configuration

echo "Validating Xray configuration..."

xray run -test -format=json -config "$TEMP_CONFIG"

info "Configuration validation passed."

# STEP 5: Backup configuration

BACKUP="${CONFIG}.backup.$(date +%Y%m%d-%H%M%S)"

cp -p "$CONFIG" "$BACKUP"

info "Backup saved: $BACKUP"

# STEP 6: Apply configuration

cat "$TEMP_CONFIG" > "$CONFIG"

# Restart and rollback if unsuccessful

if ! systemctl restart xray; then
    cp -p "$BACKUP" "$CONFIG"
    systemctl restart xray
    error "Restart failed. Backup restored."
fi

sleep 2

if ! systemctl is-active --quiet xray ||
   [[ -z "$(ss -H -ltnp "sport = :$PORT" | grep xray)" ]]; then

    cp -p "$BACKUP" "$CONFIG"
    systemctl restart xray
    error "XHTTP failed to start. Backup restored."

fi

info "Xray restarted successfully."

# STEP 7: Configure firewall

if [[ "$FIREWALL" =~ ^[Yy]$ ]]; then

    if command -v ufw >/dev/null; then
        ufw allow "$PORT/tcp"
    else
        echo "[WARNING] UFW is not installed."
    fi

fi

# STEP 8: Save connection links and QR codes

python3 - "$TEMP_LINKS" "$OUTPUT_DIR" "$PORT" <<'PYTHON'

import json
import sys
import re
import shutil
import subprocess
from pathlib import Path

links_file, directory, port = sys.argv[1:]

directory = Path(directory)
directory.mkdir(mode=0o700, exist_ok=True)

with open(links_file) as f:
    links = json.load(f)

for item in links:

    name = re.sub(r"[^a-zA-Z0-9_-]", "_", item["name"])
    link = item["link"]

    filename = directory / f"{name}-xhttp-{port}.txt"
    filename.write_text(link + "\n")
    filename.chmod(0o600)

    print("\n======================================")
    print(f"Client: {name}")
    print("======================================")
    print(link)
    print()

    if shutil.which("qrencode"):

        subprocess.run(
            ["qrencode", "-t", "ansiutf8", link],
            check=True
        )

        png = directory / f"{name}-xhttp-{port}.png"

        subprocess.run(
            ["qrencode", "-s", "8", "-o", str(png), link],
            check=True
        )

        png.chmod(0o600)

    print(f"Saved: {filename}")

if not links:
    print("[WARNING] No matching saved VLESS links found.")
    print("Configure the client manually.")

PYTHON

echo
echo "======================================"
echo "       XHTTP SETUP COMPLETE"
echo "======================================"
echo "Port      : $PORT"
echo "Transport : XHTTP"
echo "Security  : REALITY"
echo "Path      : $XHTTP_PATH"
echo "Mode      : $MODE"
echo "Backup    : $BACKUP"
echo
echo "Existing TCP configuration preserved."
echo "Allow TCP $PORT in your VPS provider firewall."
echo

ss -ltnp "sport = :$PORT"

free -m
