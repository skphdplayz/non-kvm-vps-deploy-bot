#!/usr/bin/env bash
set -Eeuo pipefail

APP_DIR="/opt/alooz-vps-bot"
SERVICE="alooz-vps-bot"
NODE_MAJOR=20

clear 2>/dev/null || true
printf '\n'
printf '  ╔══════════════════════════════════════════════╗\n'
printf '  ║              ALOOZ HOSTING                  ║\n'
printf '  ║          VPS DEPLOYMENT SYSTEM              ║\n'
printf '  ╚══════════════════════════════════════════════╝\n\n'

if [[ $EUID -ne 0 ]]; then
  echo "Please run as root: sudo bash install.sh"
  exit 1
fi

if [[ ! -r /etc/os-release ]]; then
  echo "Unsupported operating system: /etc/os-release not found."
  exit 1
fi
. /etc/os-release
if [[ "${ID:-}" != "ubuntu" && "${ID:-}" != "debian" && " ${ID_LIKE:-} " != *"debian"* ]]; then
  echo "This installer supports Debian and Ubuntu only."
  exit 1
fi

detect_virtualization() {
  echo "Virtualization: $(systemd-detect-virt 2>/dev/null || echo unknown)"
  echo "Kernel: $(uname -r)"
  echo "Docker marker: $([[ -e /.dockerenv ]] && echo yes || echo no)"
  echo "LXC marker: $(grep -Eqi 'lxc' /proc/1/cgroup 2>/dev/null && echo yes || echo no)"
}
detect_virtualization

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates gnupg build-essential python3

if ! command -v node >/dev/null 2>&1 || [[ "$(node -p 'Number(process.versions.node.split(".")[0])' 2>/dev/null || echo 0)" -lt "$NODE_MAJOR" ]]; then
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_20.x nodistro main" > /etc/apt/sources.list.d/nodesource.list
  apt-get update
  apt-get install -y nodejs
fi

mkdir -p "$APP_DIR"
cp "$(dirname "$0")/bot.js" "$APP_DIR/bot.js"
cd "$APP_DIR"
npm init -y >/dev/null
npm install --omit=dev discord.js@14

read -r -p "Discord Bot Token: " BOT_TOKEN
read -r -p "Discord Owner User ID: " OWNER_ID
read -r -p "Discord Application ID: " APP_ID
read -r -p "Guild ID for instant command updates (optional, Enter for global): " GUILD_ID

if [[ -z "$BOT_TOKEN" || -z "$OWNER_ID" || -z "$APP_ID" ]]; then
  echo "Token, Owner ID and Application ID are required."
  exit 1
fi
if ! [[ "$OWNER_ID" =~ ^[0-9]{17,20}$ && "$APP_ID" =~ ^[0-9]{17,20}$ ]]; then
  echo "Owner ID and Application ID must be valid Discord snowflake IDs."
  exit 1
fi

export BOT_TOKEN OWNER_ID APP_ID GUILD_ID
node <<'NODE'
const fs = require("fs");
fs.writeFileSync("config.json", JSON.stringify({
  token: process.env.BOT_TOKEN,
  ownerId: process.env.OWNER_ID,
  applicationId: process.env.APP_ID,
  guildId: process.env.GUILD_ID || ""
}, null, 2), { mode: 0o600 });
NODE
unset BOT_TOKEN

cat >/etc/systemd/system/${SERVICE}.service <<EOF
[Unit]
Description=ALOOZ HOSTING VPS Deploy Discord Bot
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${APP_DIR}
ExecStart=$(command -v node) ${APP_DIR}/bot.js
Restart=always
RestartSec=5
User=root
Environment=NODE_ENV=production
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

chmod 600 "$APP_DIR/config.json"
systemctl daemon-reload
systemctl enable --now "$SERVICE"

echo
echo "Installation complete. Checking service..."
sleep 2
systemctl --no-pager --full status "$SERVICE" || true

management_panel() {
  while true; do
    echo
    echo "╔══════════════════════════════════════════════╗"
    echo "║          ALOOZ HOSTING MANAGEMENT            ║"
    echo "╠══════════════════════════════════════════════╣"
    echo "║ 1. Reset Owner and Bot Token                 ║"
    echo "║ 2. Restart Bot                               ║"
    echo "║ 3. Bot Status                                ║"
    echo "║ 4. Reinstall Full Bot System                 ║"
    echo "║ 5. Uninstall Full Bot System                 ║"
    echo "║ 6. VPS Resource                              ║"
    echo "║ 7. Update Full Bot System                    ║"
    echo "║ 0. Exit                                      ║"
    echo "╚══════════════════════════════════════════════╝"
    read -r -p "Select option: " choice
    case "$choice" in
      1)
        read -r -p "New Discord Bot Token: " NEW_TOKEN
        read -r -p "New Discord Owner User ID: " NEW_OWNER
        read -r -p "Discord Application ID: " NEW_APP
        read -r -p "Guild ID (optional): " NEW_GUILD
        if [[ -n "$NEW_TOKEN" && "$NEW_OWNER" =~ ^[0-9]{17,20}$ && "$NEW_APP" =~ ^[0-9]{17,20}$ ]]; then
          NEW_TOKEN="$NEW_TOKEN" NEW_OWNER="$NEW_OWNER" NEW_APP="$NEW_APP" NEW_GUILD="$NEW_GUILD" node -e '
            const fs=require("fs");
            fs.writeFileSync(process.argv[1],JSON.stringify({
              token:process.env.NEW_TOKEN,ownerId:process.env.NEW_OWNER,
              applicationId:process.env.NEW_APP,guildId:process.env.NEW_GUILD||""
            },null,2),{mode:0o600});
          ' "$APP_DIR/config.json"
          systemctl restart "$SERVICE"
          echo "Credentials updated."
        else echo "Invalid input; credentials unchanged."; fi
        ;;
      2) systemctl restart "$SERVICE"; echo "Restart requested."; ;;
      3) systemctl --no-pager --full status "$SERVICE" || true
         echo "Recent logs:"
         journalctl -u "$SERVICE" -n 12 --no-pager || true ;;
      4)
        echo "This reinstalls the bot application only; it does NOT reinstall the VPS operating system."
        read -r -p "Type REINSTALL to continue: " confirm
        if [[ "$confirm" == "REINSTALL" ]]; then
          systemctl stop "$SERVICE" || true
          cd "$APP_DIR"
          npm install --omit=dev discord.js@14
          systemctl start "$SERVICE"
          echo "Bot application reinstalled. Existing config preserved."
        fi ;;
      5)
        echo "This removes only ALOOZ bot files and its systemd service, not the VPS or user data."
        read -r -p "Type UNINSTALL to continue: " confirm
        if [[ "$confirm" == "UNINSTALL" ]]; then
          systemctl disable --now "$SERVICE" || true
          rm -f "/etc/systemd/system/${SERVICE}.service"
          systemctl daemon-reload
          rm -rf "$APP_DIR"
          echo "ALOOZ bot system removed."
          exit 0
        fi ;;
      6)
        echo "=== CPU ==="; nproc
        echo "=== RAM ==="; free -h
        echo "=== DISK ==="; df -hT
        echo "=== LOAD ==="; uptime
        echo "=== VIRTUALIZATION ==="; detect_virtualization ;;
      7)
        echo "Update dependencies and restart the bot."
        cd "$APP_DIR"
        npm install --omit=dev discord.js@14
        systemctl restart "$SERVICE"
        echo "Update completed." ;;
      0) echo "Management panel closed."; break ;;
      *) echo "Invalid option." ;;
    esac
  done
}

management_panel
