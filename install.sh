#!/usr/bin/env bash
set -Eeuo pipefail

# ==========================================
# ALOOZ HOSTING - ONE CLICK INSTALLER
# ==========================================
GITHUB_INSTALLER_URL="https://raw.githubusercontent.com/skphdplayz/non-kvm-vps-deploy-bot/main/install.sh"
APP_DIR="/opt/alooz-vps-deploy-bot"
SERVICE="alooz-vps-bot"

# Animated Splash Screen
show_splash() {
  clear 2>/dev/null || true
  local text="ALOOZ HOSTING"
  local len=${#text}
  printf '\033[96m\n\n'
  for ((i=0; i<len; i++)); do
    printf "%s" "${text:$i:1}"
    sleep 0.08
  done
  printf '\033[0m\n'
  printf '\033[92m     VPS DEPLOYMENT SYSTEM\033[0m\n\n'
  sleep 0.5
}
show_splash

# Check Root
[[ $EUID -eq 0 ]] || { echo -e "\033[91m❌ Error: Run this installer with sudo/root.\033[0m"; exit 1; }

# Check URL
[[ "$GITHUB_INSTALLER_URL" != *YOUR_GITHUB_USERNAME* ]] || { echo -e "\033[91m❌ Error: Edit GITHUB_INSTALLER_URL at the top of install.sh first.\033[0m"; exit 1; }

export DEBIAN_FRONTEND=noninteractive

echo -e "\033[93m[1/6] Updating system and installing dependencies...\033[0m"
apt-get update -y || true
apt-get install -y curl ca-certificates python3 || true

# Install Node.js 22 if not present
if ! command -v node >/dev/null 2>&1 || [[ "$(node -p 'Number(process.versions.node.split(".")[0])')" -lt 20 ]]; then
  echo -e "\033[93m[2/6] Installing Node.js 22...\033[0m"
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
  apt-get install -y nodejs
else
  echo -e "\033[92m[2/6] Node.js is already installed.\033[0m"
fi

# Create system user
if ! id aloozbot >/dev/null 2>&1; then
  useradd --system --create-home --home-dir /var/lib/aloozbot --shell /usr/sbin/nologin aloozbot
fi
install -d -o aloozbot -g aloozbot -m 700 "$APP_DIR" "$APP_DIR/data" "$APP_DIR/keys"

echo -e "\033[93m[3/6] Extracting Bot Source Code...\033[0m"
cat > "$APP_DIR/bot.js" <<'ALOOZ_BOT_SOURCE'
//__ALOOZ_BOT_SOURCE_START__
// ALOOZ VPS Deploy Bot
require('dotenv').config();
const fs = require('node:fs');
const path = require('node:path');
const https = require('node:https');
const { Client, Events, GatewayIntentBits, EmbedBuilder, REST, Routes, SlashCommandBuilder } = require('discord.js');
const { Client: SSHClient } = require('ssh2');

const CFG = {
  token: process.env.DISCORD_TOKEN,
  ownerId: process.env.OWNER_ID,
  admins: new Set((process.env.ADMIN_IDS || '').split(',').map(x => x.trim()).filter(Boolean)),
  dbFile: path.resolve(process.env.DATA_FILE || './data/database.json'),
  sshTimeout: Number(process.env.SSH_READY_TIMEOUT_MS || 20000),
  cmdTimeout: Number(process.env.SSH_COMMAND_TIMEOUT_MS || 30000),
  sshxTimeout: Number(process.env.SSHX_INSTALL_TIMEOUT_MS || 120000),
  maxSessions: Number(process.env.MAX_SSHX_SESSIONS_PER_USER || 2)
};

if (!CFG.token || !CFG.ownerId) {
  console.error('\n❌ Missing DISCORD_TOKEN or OWNER_ID in .env');
  process.exit(1);
}

fs.mkdirSync(path.dirname(CFG.dbFile), { recursive: true, mode: 0o700 });
if (!fs.existsSync(CFG.dbFile)) fs.writeFileSync(CFG.dbFile, JSON.stringify({ servers: [], audit: [] }, null, 2), { mode: 0o600 });

function dbRead() {
  const db = JSON.parse(fs.readFileSync(CFG.dbFile, 'utf8'));
  if (!Array.isArray(db.servers)) db.servers = [];
  if (!Array.isArray(db.audit)) db.audit = [];
  return db;
}
function dbWrite(db) {
  const tmp = CFG.dbFile + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(db, null, 2), { mode: 0o600 });
  fs.renameSync(tmp, CFG.dbFile);
}
function audit(actor, action, detail) {
  const db = dbRead();
  db.audit.push({ at: new Date().toISOString(), actor, action, detail: String(detail).slice(0, 250) });
  db.audit = db.audit.slice(-1000);
  dbWrite(db);
}
const isStaff = id => id === CFG.ownerId || CFG.admins.has(id);
const getServer = id => dbRead().servers.find(s => s.id === id) || null;
const canUse = (s, user) => isStaff(user) || s.users.includes(user);
const validId = s => /^[a-zA-Z0-9_-]{2,32}$/.test(s);
const validHost = s => /^[a-zA-Z0-9.-]{1,253}$/.test(s) && !s.includes('..');

function sshConnect(server) {
  return new Promise((resolve, reject) => {
    const conn = new SSHClient();
    let settled = false;
    const timer = setTimeout(() => {
      if (!settled) { settled = true; conn.end(); reject(new Error('SSH connection timed out')); }
    }, CFG.sshTimeout);
    conn.once('ready', () => {
      if (settled) return;
      settled = true; clearTimeout(timer); resolve(conn);
    });
    conn.once('error', err => {
      if (!settled) { settled = true; clearTimeout(timer); reject(err); }
    });
    conn.connect({
      host: server.host, port: server.port || 22, username: server.username,
      privateKey: fs.readFileSync(server.keyPath),
      readyTimeout: CFG.sshTimeout, keepaliveInterval: 10000, keepaliveCountMax: 2
    });
  });
}
async function sshExec(server, command, timeout = CFG.cmdTimeout) {
  const conn = await sshConnect(server);
  return new Promise((resolve, reject) => {
    let stdout = '', stderr = '', finished = false;
    const timer = setTimeout(() => {
      if (!finished) { finished = true; conn.end(); reject(new Error('Remote command timed out')); }
    }, timeout);
    conn.exec(command, (err, stream) => {
      if (err) { clearTimeout(timer); conn.end(); return reject(err); }
      stream.on('data', d => stdout += d.toString());
      stream.stderr.on('data', d => stderr += d.toString());
      stream.on('close', code => {
        if (finished) return;
        finished = true; clearTimeout(timer); conn.end();
        resolve({ code, stdout: stdout.trim(), stderr: stderr.trim() });
      });
    });
  });
}
async function startSSHX(server) {
  const conn = await sshConnect(server);
  return new Promise((resolve, reject) => {
    let buffer = '', settled = false;
    const timer = setTimeout(() => {
      if (!settled) { settled = true; conn.end(); reject(new Error('SSHX URL not received before timeout. Check curl, outbound HTTPS and SSHX compatibility on the VPS.')); }
    }, CFG.sshxTimeout);
    const command = "bash -lc 'curl -fsS https://sshx.io/get | sh -s run'";
    conn.exec(command, (err, stream) => {
      if (err) { clearTimeout(timer); conn.end(); return reject(err); }
      const inspect = chunk => {
        buffer += chunk.toString();
        const url = buffer.match(/https:\/\/sshx\.io\/[^\s"'<>]+/i);
        if (url && !settled) {
          settled = true; clearTimeout(timer);
          resolve({ conn, stream, url: url[0] });
        }
      };
      stream.on('data', inspect);
      stream.stderr.on('data', inspect);
      stream.on('close', code => {
        if (settled) return;
        settled = true; clearTimeout(timer); conn.end();
        reject(new Error(`SSHX exited without a share URL (exit ${code}). ${buffer.slice(-700)}`));
      });
      stream.on('error', e => {
        if (!settled) { settled = true; clearTimeout(timer); conn.end(); reject(e); }
      });
    });
  });
}

const OPS = {
  'vps-status': { desc:'Overall VPS health summary', cmd:"printf 'HOST='; hostname; printf '\\nUPTIME='; uptime -p 2>/dev/null || uptime; printf '\\nLOAD='; cat /proc/loadavg; printf '\\nMEM='; free -h 2>/dev/null | awk '/Mem:/ {print $3 \"/\" $2}'; printf '\\nDISK='; df -h / | awk 'NR==2 {print $5 \" used\"}'" },
  'vps-os': { desc:'Show Linux distribution and version', cmd:"cat /etc/os-release 2>/dev/null || uname -a" },
  'vps-uptime': { desc:'Show VPS uptime', cmd:'uptime -p 2>/dev/null || uptime' },
  'vps-cpu': { desc:'Show CPU usage snapshot', cmd:"top -bn1 2>/dev/null | head -n 5 || cat /proc/loadavg" },
  'vps-ram': { desc:'Show RAM usage', cmd:'free -h 2>/dev/null || cat /proc/meminfo | head -n 12' },
  'vps-disk': { desc:'Show filesystem disk usage', cmd:'df -hT' },
  'vps-load': { desc:'Show system load averages', cmd:'cat /proc/loadavg' },
  'vps-network': { desc:'Show network interfaces and addresses', cmd:'ip -brief address 2>/dev/null || ifconfig 2>/dev/null || hostname -I' },
  'vps-ip': { desc:'Show public IP address', cmd:'curl -4 -fsS --max-time 8 https://api.ipify.org || hostname -I' },
  'vps-hostname': { desc:'Show or check VPS hostname', cmd:'hostname -f 2>/dev/null || hostname' },
  'vps-kernel': { desc:'Show Linux kernel version', cmd:'uname -r' },
  'vps-arch': { desc:'Show system architecture', cmd:'uname -m' },
  'vps-processes': { desc:'List top processes by CPU', cmd:'ps aux --sort=-%cpu | head -n 16' },
  'vps-top': { desc:'Show live resource snapshot', cmd:'top -bn1 2>/dev/null | head -n 18 || ps aux | head -n 18' },
  'vps-services': { desc:'List running system services', cmd:'systemctl list-units --type=service --state=running --no-pager 2>&1 | head -n 35' },
  'vps-failed-services': { desc:'List failed system services', cmd:'systemctl --failed --no-pager 2>&1 | head -n 30' },
  'vps-users': { desc:'List logged-in users', cmd:'who' },
  'vps-who': { desc:'Show current login sessions', cmd:'w' },
  'vps-time': { desc:'Show VPS timezone and clock', cmd:'timedatectl 2>&1 | head -n 18 || date' },
  'vps-date': { desc:'Show VPS date and time', cmd:'date -Is' },
  'vps-dns': { desc:'Show configured DNS resolvers', cmd:'cat /etc/resolv.conf' },
  'vps-ports': { desc:'Show listening TCP and UDP ports', cmd:'ss -tulpen 2>/dev/null | head -n 35 || netstat -tulpen 2>/dev/null | head -n 35' },
  'vps-firewall': { desc:'Show firewall status (read-only)', cmd:'(ufw status verbose 2>/dev/null || true); (firewall-cmd --state 2>/dev/null || true); (iptables -S 2>/dev/null | head -n 20 || true)' },
  'vps-inodes': { desc:'Show inode usage', cmd:'df -ih' },
  'vps-swap': { desc:'Show swap usage', cmd:'free -h; echo; swapon --show 2>/dev/null || true' },
  'vps-mounts': { desc:'Show mounted filesystems', cmd:'findmnt -rno TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null | head -n 35 || mount | head -n 35' },
  'vps-block-devices': { desc:'Show block devices', cmd:'lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS 2>/dev/null || cat /proc/partitions' },
  'vps-virt': { desc:'Detect virtualization (KVM is not required)', cmd:'systemd-detect-virt 2>/dev/null || echo unknown; echo; lscpu 2>/dev/null | grep -E "Architecture|CPU\\(s\\)|Model name|Virtualization" | head -n 10' },
  'vps-java': { desc:'Check Java version', cmd:'java -version 2>&1 || echo Java-not-installed' },
  'vps-node': { desc:'Check Node.js and npm versions', cmd:'(node -v 2>/dev/null || echo Node.js-not-installed); (npm -v 2>/dev/null || true)' },
  'vps-python': { desc:'Check Python versions', cmd:'(python3 --version 2>&1 || true); (python --version 2>&1 || true)' },
  'vps-git': { desc:'Check Git version', cmd:'git --version 2>/dev/null || echo Git-not-installed' },
  'vps-nginx-status': { desc:'Check Nginx service status', cmd:'systemctl is-active nginx 2>&1; systemctl --no-pager --full status nginx 2>&1 | tail -n 12' },
  'vps-apache-status': { desc:'Check Apache service status', cmd:'(systemctl is-active apache2 2>/dev/null || systemctl is-active httpd 2>/dev/null || true); (systemctl --no-pager status apache2 2>/dev/null || systemctl --no-pager status httpd 2>/dev/null || true) | tail -n 12' },
  'vps-mysql-status': { desc:'Check MySQL/MariaDB status', cmd:'(systemctl is-active mysql 2>/dev/null || systemctl is-active mariadb 2>/dev/null || true); (systemctl --no-pager status mysql 2>/dev/null || systemctl --no-pager status mariadb 2>/dev/null || true) | tail -n 12' },
  'vps-postgres-status': { desc:'Check PostgreSQL status', cmd:'systemctl is-active postgresql 2>&1; systemctl --no-pager status postgresql 2>&1 | tail -n 12' },
  'vps-redis-status': { desc:'Check Redis status', cmd:'systemctl is-active redis-server 2>/dev/null || systemctl is-active redis 2>/dev/null || true' },
  'vps-disk-usage': { desc:'Show largest top-level directories', cmd:'du -xhd1 / 2>/dev/null | sort -h | tail -n 12' },
  'vps-memory-detail': { desc:'Show detailed memory statistics', cmd:'cat /proc/meminfo | head -n 22' },
  'vps-cpu-info': { desc:'Show CPU model and core details', cmd:'lscpu 2>/dev/null | head -n 22 || cat /proc/cpuinfo | head -n 30' },
  'vps-firewall-status': { desc:'Check UFW/firewalld status', cmd:'(ufw status verbose 2>/dev/null || echo UFW-unavailable); (firewall-cmd --state 2>/dev/null || echo firewalld-unavailable)' },
  'vps-service-status': { desc:'Check a system service status', service:true, cmd:'status' },
  'vps-service-start': { desc:'Start a system service (staff only)', service:true, staff:true, cmd:'start' },
  'vps-service-stop': { desc:'Stop a system service (staff only)', service:true, staff:true, cmd:'stop' },
  'vps-service-restart': { desc:'Restart a system service (staff only)', service:true, staff:true, cmd:'restart' },
  'vps-service-enable': { desc:'Enable service at boot (staff only)', service:true, staff:true, cmd:'enable' },
  'vps-service-disable': { desc:'Disable service at boot (staff only)', service:true, staff:true, cmd:'disable' },
  'vps-log': { desc:'Read recent logs for a system service', service:true, cmd:'logs' },
  'vps-update': { desc:'Refresh apt package lists (staff only)', staff:true, cmd:'apt-get update' },
  'vps-upgrade': { desc:'Upgrade installed apt packages (staff only)', staff:true, cmd:'apt-get upgrade -y' },
  'vps-clean': { desc:'Clean apt cache and unused packages (staff only)', staff:true, cmd:'apt-get autoremove -y && apt-get clean' },
  'vps-reboot': { desc:'Reboot VPS after explicit confirmation (owner/admin)', staff:true, reboot:true, cmd:'systemctl reboot' },
  'vps-ping': { desc:'Ping a hostname or IP address', ping:true, cmd:'ping' },
  'vps-traceroute': { desc:'Trace route to a hostname or IP', ping:true, cmd:'trace' }
};

const opDefs = Object.entries(OPS).map(([name, op]) => {
  const b = new SlashCommandBuilder().setName(name).setDescription(op.desc)
    .addStringOption(o => o.setName('id').setDescription('Registered VPS ID').setRequired(true));
  if (op.service) b.addStringOption(o => o.setName('service').setDescription('Linux service name (letters, digits, . _ - @)').setRequired(true));
  if (op.ping) b.addStringOption(o => o.setName('host').setDescription('Hostname or IP address').setRequired(true));
  if (op.reboot) b.addStringOption(o => o.setName('confirm').setDescription('Type REBOOT to confirm').setRequired(true));
  return b;
});

const commandDefs = [
  new SlashCommandBuilder().setName('ping').setDescription('Check bot latency'),
  new SlashCommandBuilder().setName('help').setDescription('Show bot commands'),
  new SlashCommandBuilder().setName('vps-add').setDescription('Owner/admin: register VPS via SSH key on bot host')
    .addStringOption(o => o.setName('id').setDescription('Unique VPS ID').setRequired(true))
    .addStringOption(o => o.setName('host').setDescription('Hostname or IP').setRequired(true))
    .addIntegerOption(o => o.setName('port').setDescription('SSH port, default 22').setMinValue(1).setMaxValue(65535))
    .addStringOption(o => o.setName('username').setDescription('SSH login username').setRequired(true))
    .addStringOption(o => o.setName('key-path').setDescription('Absolute private key path on bot host').setRequired(true))
    .addStringOption(o => o.setName('label').setDescription('Customer-facing VPS name').setRequired(true)),
  new SlashCommandBuilder().setName('vps-list').setDescription('List VPS assigned to you'),
  new SlashCommandBuilder().setName('vps-info').setDescription('Show VPS system information')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true)),
  new SlashCommandBuilder().setName('vps-assign').setDescription('Owner/admin: assign VPS to customer')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true))
    .addUserOption(o => o.setName('user').setDescription('Customer Discord user').setRequired(true)),
  new SlashCommandBuilder().setName('vps-unassign').setDescription('Owner/admin: revoke customer VPS access')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true))
    .addUserOption(o => o.setName('user').setDescription('Customer Discord user').setRequired(true)),
  new SlashCommandBuilder().setName('vps-remove').setDescription('Owner/admin: remove VPS record only')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true)),
  new SlashCommandBuilder().setName('sshx').setDescription('Create SSHX terminal for assigned VPS')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true))
].concat(opDefs).map(c => c.toJSON());

// Auto Fetch Client ID
async function getClientId(token) {
  return new Promise((resolve, reject) => {
    const req = https.get('https://discord.com/api/v10/users/@me', {
      headers: { Authorization: `Bot ${token}` }
    }, res => {
      let data = '';
      res.on('data', d => data += d);
      res.on('end', () => {
        try {
          const json = JSON.parse(data);
          if (json.id) resolve(json.id);
          else reject(new Error('Invalid Token or could not fetch Client ID'));
        } catch (e) { reject(e); }
      });
    });
    req.on('error', reject);
  });
}

async function registerCommands(token, clientId) {
  const rest = new REST({ version: '10' }).setToken(token);
  await rest.put(Routes.applicationCommands(clientId), { body: commandDefs });
  console.log('Discord slash commands registered globally.');
}

const bot = new Client({ intents: [GatewayIntentBits.Guilds] });
const sessions = new Map();
const sessionCounts = userId => [...sessions.values()].filter(s => s.userId === userId).length;

bot.once(Events.ClientReady, c => console.log(`ALOOZ VPS Deploy Bot online: ${c.user.tag}`));
bot.on(Events.InteractionCreate, async i => {
  if (!i.isChatInputCommand()) return;
  const uid = i.user.id, name = i.commandName;
  const fail = async msg => {
    const p = { content: `❌ ${msg}`, ephemeral: true };
    if (i.deferred || i.replied) return i.followUp(p);
    return i.reply(p);
  };
  try {
    if (name === 'ping') return i.reply({ content: `🏓 Pong • ${bot.ws.ping}ms`, ephemeral: true });
    if (name === 'help') return i.reply({
      content: '**ALOOZ HOSTING • VPS MANAGEMENT**\nCore: `/ping`, `/help`, `/vps-add`, `/vps-list`, `/vps-info`, `/vps-assign`, `/vps-unassign`, `/vps-remove`, `/sshx`\n\n**50+ VPS tools:**\n' + Object.keys(OPS).map(x => '`/' + x + '`').join(', ') + '\n\nCustomer: own assigned VPS only. Owner/Admin: maintenance and service controls.',
      ephemeral: true
    });

    if (['vps-add','vps-assign','vps-unassign','vps-remove'].includes(name) && !isStaff(uid))
      return fail('Only the configured owner/admin can manage VPS records.');

    if (name === 'vps-add') {
      const id = i.options.getString('id').trim();
      const host = i.options.getString('host').trim();
      const username = i.options.getString('username').trim();
      const keyPath = path.resolve(i.options.getString('key-path').trim());
      const label = i.options.getString('label').trim().slice(0, 80);
      const port = i.options.getInteger('port') || 22;
      if (!validId(id)) throw new Error('VPS ID must be 2-32 letters, digits, _ or -.');
      if (!validHost(host)) throw new Error('Invalid hostname/IP.');
      if (!/^[a-z_][a-z0-9_-]{0,31}$/i.test(username)) throw new Error('Invalid SSH username.');
      if (!fs.existsSync(keyPath) || !fs.statSync(keyPath).isFile()) throw new Error('Private key file not found on bot host.');
      if ((fs.statSync(keyPath).mode & 0o077) !== 0) throw new Error('Private key permissions too open. Run chmod 600.');
      const server = { id, host, port, username, keyPath, label, users: [], createdBy: uid };
      const conn = await sshConnect(server); conn.end();
      const db = dbRead();
      if (db.servers.some(s => s.id === id)) throw new Error('VPS ID already exists.');
      db.servers.push(server); dbWrite(db); audit(uid, 'vps-add', id);
      return i.reply({ content: `✅ Added **${label}** (\`${id}\`) and verified SSH. Assign a customer using \`/vps-assign\`.`, ephemeral: true });
    }

    if (name === 'vps-list') {
      const items = dbRead().servers.filter(s => canUse(s, uid));
      return i.reply({ content: items.length ? items.map(s => `• **${s.label}** — \`${s.id}\` — \`${s.host}:${s.port}\``).join('\n') : 'No VPS assigned to your account.', ephemeral: true });
    }

    if (name === 'vps-info') {
      await i.deferReply({ ephemeral: true });
      const id = i.options.getString('id'), s = getServer(id);
      if (!s) throw new Error('VPS not found.');
      if (!canUse(s, uid)) throw new Error('You do not have access to this VPS.');
      const cmd = "printf 'HOST='; hostname; printf '\\nOS='; . /etc/os-release 2>/dev/null; echo \"${PRETTY_NAME:-unknown}\"; printf '\\nKERNEL='; uname -r; printf '\\nARCH='; uname -m; printf '\\nUPTIME='; uptime -p 2>/dev/null || uptime; printf '\\nCPU='; getconf _NPROCESSORS_ONLN; printf '\\nMEMORY='; free -h 2>/dev/null | awk '/Mem:/ {print $3 \"/\" $2}'; printf '\\nDISK='; df -h / | awk 'NR==2 {print $3 \"/\" $2 \" (\" $5 \")\"}'; printf '\\nVIRT='; systemd-detect-virt 2>/dev/null || echo unknown";
      const r = await sshExec(s, cmd);
      if (r.code !== 0) throw new Error(r.stderr || 'Remote info command failed.');
      audit(uid, 'vps-info', id);
      return i.editReply({ embeds: [new EmbedBuilder().setTitle(`🖥️ ${s.label}`).setDescription('```text\n' + r.stdout.slice(0, 1700) + '\n```').setColor(0x5865F2)] });
    }

    if (name === 'vps-assign' || name === 'vps-unassign') {
      const id = i.options.getString('id'), user = i.options.getUser('user');
      const db = dbRead(), s = db.servers.find(x => x.id === id);
      if (!s) throw new Error('VPS not found.');
      s.users = s.users || [];
      if (name === 'vps-assign' && !s.users.includes(user.id)) s.users.push(user.id);
      if (name === 'vps-unassign') s.users = s.users.filter(x => x !== user.id);
      dbWrite(db); audit(uid, name, `${id} -> ${user.id}`);
      return i.reply({ content: `✅ ${name === 'vps-assign' ? 'Assigned' : 'Revoked access for'} <@${user.id}> on VPS \`${id}\`.`, ephemeral: true, allowedMentions: { users: [user.id] } });
    }

    if (name === 'vps-remove') {
      const id = i.options.getString('id'), db = dbRead();
      const before = db.servers.length;
      db.servers = db.servers.filter(s => s.id !== id);
      if (before === db.servers.length) throw new Error('VPS not found.');
      dbWrite(db); audit(uid, 'vps-remove', id);
      return i.reply({ content: `✅ Removed VPS record \`${id}\`. The actual VPS is not deleted.`, ephemeral: true });
    }

    if (name === 'sshx') {
      await i.deferReply({ ephemeral: true });
      const id = i.options.getString('id'), s = getServer(id);
      if (!s) throw new Error('VPS not found.');
      if (!canUse(s, uid)) throw new Error('You do not have access to this VPS.');
      if (sessionCounts(uid) >= CFG.maxSessions) throw new Error(`Session limit reached (${CFG.maxSessions}).`);
      const session = await startSSHX(s);
      const key = `${uid}:${id}:${Date.now()}`;
      sessions.set(key, { userId: uid, conn: session.conn, stream: session.stream });
      audit(uid, 'sshx-start', id);
      await i.editReply({ content: `🔐 **SSHX terminal for ${s.label}**\n${session.url}\n\n⚠️ Treat this link like a password. Anyone with it may access the terminal. Do not share publicly.` });
      const cleanup = setTimeout(() => {
        const active = sessions.get(key);
        if (active) { try { active.stream.close(); } catch {} try { active.conn.end(); } catch {} sessions.delete(key); }
      }, 60 * 60 * 1000);
      cleanup.unref();
      return;
    }
    if (OPS[name]) {
      const op = OPS[name];
      const id = i.options.getString('id');
      const server = getServer(id);
      if (!server) throw new Error('VPS not found.');
      if (!canUse(server, uid)) throw new Error('You do not have access to this VPS.');
      if (op.staff && !isStaff(uid)) throw new Error('Only Owner/Admin can run this operation.');
      let command = op.cmd;
      if (op.service) {
        const service = i.options.getString('service').trim();
        if (!/^[A-Za-z0-9_.@-]{1,80}$/.test(service)) throw new Error('Invalid service name.');
        if (op.cmd === 'logs') command = `journalctl -u '${service}' -n 35 --no-pager 2>&1`;
        else command = `systemctl ${op.cmd} '${service}' 2>&1`;
      }
      if (op.ping) {
        const host = i.options.getString('host').trim();
        if (!/^[A-Za-z0-9.-]{1,253}$/.test(host) || host.startsWith('-') || host.includes('..')) throw new Error('Invalid hostname or IP.');
        command = op.cmd === 'ping' ? `ping -c 4 -W 2 '${host}' 2>&1` : `(traceroute -m 12 -w 1 '${host}' 2>&1 || tracepath -m 12 '${host}' 2>&1 || echo 'Install traceroute or tracepath to use route tracing.')`;
      }
      if (op.reboot && i.options.getString('confirm') !== 'REBOOT') throw new Error('Confirmation text must be exactly REBOOT.');
      if (op.staff) command = `if [ \"$(id -u)\" -eq 0 ]; then ${command}; elif command -v sudo >/dev/null 2>&1; then sudo -n ${command}; else echo 'Root or passwordless sudo is required.'; exit 1; fi`;
      await i.deferReply({ ephemeral: true });
      const timeout = ['vps-upgrade','vps-update','vps-clean'].includes(name) ? 10 * 60 * 1000 : CFG.cmdTimeout;
      const result = await sshExec(server, command, timeout);
      audit(uid, name, id);
      const output = (result.stdout || result.stderr || '(Command completed with no output)').slice(0, 1750);
      return i.editReply({ embeds: [new EmbedBuilder().setTitle(`ALOOZ • ${name}`).setDescription('```text\n' + output.replace(/```/g, '   ') + '\n```').setFooter({ text: `VPS: ${server.label} • Exit code: ${result.code}` }).setColor(result.code === 0 ? 0x2ECC71 : 0xE67E22)] });
    }

  } catch (e) {
    console.error(`[${name}]`, e);
    return fail(e.message || 'Unexpected error.');
  }
});

(async () => {
  try {
    const clientId = await getClientId(CFG.token);
    await registerCommands(CFG.token, clientId);
    await bot.login(CFG.token);
  } catch (err) {
    console.error('Startup failed:', err);
    process.exit(1);
  }
})();

async function shutdown() {
  for (const s of sessions.values()) {
    try { s.stream.close(); } catch {}
    try { s.conn.end(); } catch {}
  }
  bot.destroy();
  process.exit(0);
}
process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);

//__ALOOZ_BOT_SOURCE_END__
ALOOZ_BOT_SOURCE

echo -e "\033[93m[4/6] Configuring Environment Variables...\033[0m"
chown aloozbot:aloozbot "$APP_DIR/bot.js"
chmod 640 "$APP_DIR/bot.js"
node --check "$APP_DIR/bot.js" || { echo -e "\033[91m❌ Bot source code syntax error!\033[0m"; exit 1; }

if [[ ! -f "$APP_DIR/.env" ]]; then
  echo ""
  read -rsp 'Discord Bot Token: ' BOT_TOKEN; echo ""
  read -rp 'Owner Discord User ID: ' OWNER_ID
  read -rp 'Admin Discord User IDs (comma-separated, optional): ' ADMIN_IDS
  
  [[ -n "$BOT_TOKEN" && -n "$OWNER_ID" ]] || { echo -e "\033[91m❌ Token and Owner ID are required.\033[0m"; exit 1; }
  [[ "$OWNER_ID" =~ ^[0-9]{17,20}$ ]] || { echo -e "\033[91m❌ Owner ID must be 17-20 digits.\033[0m"; exit 1; }
  
  cat > "$APP_DIR/.env" <<EOF
DISCORD_TOKEN=$BOT_TOKEN
OWNER_ID=$OWNER_ID
ADMIN_IDS=$ADMIN_IDS
DATA_FILE=./data/database.json
SSH_READY_TIMEOUT_MS=20000
SSH_COMMAND_TIMEOUT_MS=30000
SSHX_INSTALL_TIMEOUT_MS=120000
MAX_SSHX_SESSIONS_PER_USER=2
EOF
  unset BOT_TOKEN
  chmod 600 "$APP_DIR/.env"; chown aloozbot:aloozbot "$APP_DIR/.env"
  echo -e "\033[92m✅ .env file created successfully.\033[0m"
else
  echo -e "\033[92m✅ Existing credentials found; keeping them.\033[0m"
fi

echo -e "\033[93m[5/6] Installing Node.js Dependencies...\033[0m"
cat > "$APP_DIR/package.json" <<'EOF'
{"name":"alooz-vps-deploy-bot","version":"1.0.0","private":true,"main":"bot.js","engines":{"node":">=20"},"dependencies":{"discord.js":"^14.27.0","dotenv":"^16.4.7","ssh2":"^1.16.0"}}
EOF
chown aloozbot:aloozbot "$APP_DIR/package.json"
cd "$APP_DIR"
runuser -u aloozbot -- npm install --omit=dev || { echo -e "\033[91m❌ NPM Install failed!\033[0m"; exit 1; }

echo -e "\033[93m[6/6] Setting up Systemd Service & Panel...\033[0m"
cat > "/etc/systemd/system/${SERVICE}.service" <<EOF
[Unit]
Description=ALOOZ VPS Deploy Discord Bot
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=aloozbot
Group=aloozbot
WorkingDirectory=$APP_DIR
ExecStart=$(command -v node) $APP_DIR/bot.js
Restart=always
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ReadWritePaths=$APP_DIR/data $APP_DIR/keys
ProtectHome=true
[Install]
WantedBy=multi-user.target
EOF

cat > /usr/local/bin/alooz-panel <<'PANEL'
#!/usr/bin/env bash
set -Eeuo pipefail
APP_DIR="/opt/alooz-vps-deploy-bot"
SERVICE="alooz-vps-bot"
ENV_FILE="$APP_DIR/.env"
INSTALLER_URL="__INSTALLER_URL__"
need_root() { [[ $EUID -eq 0 ]] || { echo 'Run: sudo alooz-panel'; exit 1; }; }
pause() { echo; read -rp 'Press Enter to continue...' _; }
while true; do
  clear 2>/dev/null || true
  printf '\033[96m'
  echo '       A L O O Z   H O S T I N G'
  printf '\033[0m'
  echo '      VPS DEPLOY BOT MANAGEMENT PANEL'
  echo '[1] Reset Owner ID & Bot Token'
  echo '[2] Bot Status'
  echo '[3] Update System'
  echo '[4] Restart Bot'
  echo '[5] Uninstall Full System'
  echo '[0] Exit'
  read -rp 'Select option: ' choice
  case "$choice" in
    1)
      need_root
      read -rsp 'New Discord Bot Token: ' token; echo
      read -rp 'New Owner Discord User ID: ' owner
      read -rp 'New Admin IDs (blank keeps current): ' admins
      if [[ -z "$token" || ! "$owner" =~ ^[0-9]{17,20}$ ]]; then echo 'Invalid token or Owner ID.'; pause; continue; fi
      python3 - "$ENV_FILE" "$token" "$owner" "$admins" <<'PYENV'
import sys
p, token, owner, admins = sys.argv[1:]
lines=open(p,encoding='utf-8').read().splitlines()
vals={'DISCORD_TOKEN':token,'OWNER_ID':owner}
if admins: vals['ADMIN_IDS']=admins
seen=set(); out=[]
for line in lines:
    if '=' in line and not line.lstrip().startswith('#'):
        k=line.split('=',1)[0]
        if k in vals: out.append(k+'='+vals[k]); seen.add(k); continue
    out.append(line)
for k,v in vals.items():
    if k not in seen: out.append(k+'='+v)
open(p,'w',encoding='utf-8').write('\n'.join(out)+'\n')
PYENV
      chmod 600 "$ENV_FILE"
      chown aloozbot:aloozbot "$ENV_FILE"
      systemctl restart "$SERVICE"
      echo 'Credentials updated; bot restarted.'
      pause
      ;;
    2)
      systemctl --no-pager --full status "$SERVICE" || true
      journalctl -u "$SERVICE" -n 25 --no-pager || true
      pause
      ;;
    3)
      need_root
      tmp="$APP_DIR/installer-update.sh"
      curl -fsSL --retry 3 "$INSTALLER_URL" -o "$tmp"
      newbot="$APP_DIR/bot.js.new"
      awk '/^\/\/__ALOOZ_BOT_SOURCE_START__$/{copy=1;next}/^\/\/__ALOOZ_BOT_SOURCE_END__$/{copy=0}copy' "$tmp" > "$newbot"
      rm -f "$tmp"
      if [[ ! -s "$newbot" ]]; then rm -f "$newbot"; echo 'Could not extract bot source.'; pause; continue; fi
      node --check "$newbot"
      chown aloozbot:aloozbot "$newbot"; chmod 640 "$newbot"; mv "$newbot" "$APP_DIR/bot.js"
      cd "$APP_DIR"; runuser -u aloozbot -- npm install --omit=dev
      systemctl restart "$SERVICE"
      echo 'Bot updated and restarted.'
      pause
      ;;
    4)
      need_root
      systemctl restart "$SERVICE"
      systemctl --no-pager --full status "$SERVICE" || true
      pause
      ;;
    5)
      need_root
      echo 'This permanently deletes bot code, token, customer VPS registry and stored SSH keys.'
      read -rp 'Type DELETE ALOOZ to confirm: ' confirm
      if [[ "$confirm" == 'DELETE ALOOZ' ]]; then
        systemctl disable --now "$SERVICE" 2>/dev/null || true
        rm -f "/etc/systemd/system/${SERVICE}.service" /usr/local/bin/alooz-panel
        systemctl daemon-reload
        rm -rf "$APP_DIR"
        echo 'ALOOZ VPS Deploy Bot completely removed.'
        exit 0
      else
        echo 'Uninstall cancelled.'
      fi
      pause
      ;;
    0) exit 0 ;;
    *) echo 'Invalid option.'; pause ;;
  esac
done
PANEL

sed -i "s|__INSTALLER_URL__|$GITHUB_INSTALLER_URL|g" /usr/local/bin/alooz-panel
chmod 755 /usr/local/bin/alooz-panel
systemctl daemon-reload
systemctl enable --now "$SERVICE"

echo ""
echo -e "\033[92m━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\033[0m"
echo -e "\033[92m✓ ALOOZ HOSTING VPS DEPLOY BOT INSTALLED\033[0m"
echo -e "\033[92m━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\033[0m"
echo -e "Management panel: \033[96msudo alooz-panel\033[0m"
echo -e "Bot service:      \033[96msystemctl status $SERVICE\033[0m"
echo -e "Live logs:        \033[96mjournalctl -u $SERVICE -f\033[0m"
echo -e "\033[92m━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\033[0m"