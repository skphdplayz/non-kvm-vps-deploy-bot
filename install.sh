#!/usr/bin/env bash
set -Eeuo pipefail

# ==========================================
# ALOOZ HOSTING - ONE CLICK INSTALLER (NON-SYSTEMD FIXED)
# ==========================================
GITHUB_INSTALLER_URL="https://raw.githubusercontent.com/skphdplayz/non-kvm-vps-deploy-bot/main/install.sh"
APP_DIR="/opt/alooz-vps-deploy-bot"
SERVICE="alooz-vps-bot"

# Animated Splash Screen
show_splash() {
  clear 2>/dev/null || true
  local text="ALOOZ HOSTING"
  printf '\033[96m\n\n'
  for ((i=0; i<${#text}; i++)); do
    printf "%s" "${text:$i:1}"; sleep 0.05
  done
  printf '\033[0m\n'
  printf '\033[92m     VPS DEPLOYMENT SYSTEM\033[0m\n\n'
  sleep 0.5
}

# Check Root
[[ $EUID -eq 0 ]] || { echo -e "\033[91m❌ Error: Run this installer with sudo/root.\033[0m"; exit 1; }

show_splash

echo -e "\033[93m--- INITIAL SETUP ---\033[0m"
while true; do
  read -rsp 'Discord Bot Token: ' BOT_TOKEN; echo ""
  [[ -n "$BOT_TOKEN" ]] && break || echo -e "\033[91m❌ Token cannot be empty.\033[0m"
done
while true; do
  read -rp 'Owner Discord User ID: ' OWNER_ID
  [[ "$OWNER_ID" =~ ^[0-9]{17,20}$ ]] && break || echo -e "\033[91m❌ Invalid Owner ID (17-20 digits).\033[0m"
done

export DEBIAN_FRONTEND=noninteractive
echo -e "\n\033[93m[1/5] Updating system...\033[0m"
apt-get update -y >/dev/null 2>&1 || true
apt-get install -y curl ca-certificates python3 cron >/dev/null 2>&1 || true

if ! command -v node >/dev/null 2>&1 || [[ "$(node -p 'Number(process.versions.node.split(".")[0])')" -lt 20 ]]; then
  echo -e "\033[93m[2/5] Installing Node.js 22...\033[0m"
  curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null 2>&1
  apt-get install -y nodejs >/dev/null 2>&1
else
  echo -e "\033[92m[2/5] Node.js is already installed.\033[0m"
fi

if ! id aloozbot >/dev/null 2>&1; then
  useradd --system --create-home --home-dir /var/lib/aloozbot --shell /usr/sbin/nologin aloozbot
fi
install -d -o aloozbot -g aloozbot -m 700 "$APP_DIR" "$APP_DIR/data" "$APP_DIR/keys"

echo -e "\033[93m[3/5] Extracting Bot Source Code...\033[0m"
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
      if (!settled) { settled = true; conn.end(); reject(new Error('SSHX URL not received before timeout.')); }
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
        reject(new Error(`SSHX exited without URL (exit ${code}). ${buffer.slice(-700)}`));
      });
      stream.on('error', e => {
        if (!settled) { settled = true; clearTimeout(timer); conn.end(); reject(e); }
      });
    });
  });
}

const OPS = {
  'vps-status': { desc:'Overall VPS health summary', cmd:"printf 'HOST='; hostname; printf '\\nUPTIME='; uptime -p 2>/dev/null || uptime; printf '\\nLOAD='; cat /proc/loadavg; printf '\\nMEM='; free -h 2>/dev/null | awk '/Mem:/ {print $3 \"/\" $2}'; printf '\\nDISK='; df -h / | awk 'NR==2 {print $5 \" used\"}'" },
  'vps-os': { desc:'Show Linux distribution', cmd:"cat /etc/os-release 2>/dev/null || uname -a" },
  'vps-uptime': { desc:'Show VPS uptime', cmd:'uptime -p 2>/dev/null || uptime' },
  'vps-cpu': { desc:'Show CPU usage', cmd:"top -bn1 2>/dev/null | head -n 5 || cat /proc/loadavg" },
  'vps-ram': { desc:'Show RAM usage', cmd:'free -h 2>/dev/null || cat /proc/meminfo | head -n 12' },
  'vps-disk': { desc:'Show disk usage', cmd:'df -hT' },
  'vps-load': { desc:'Show load averages', cmd:'cat /proc/loadavg' },
  'vps-network': { desc:'Show network interfaces', cmd:'ip -brief address 2>/dev/null || ifconfig 2>/dev/null || hostname -I' },
  'vps-ip': { desc:'Show public IP', cmd:'curl -4 -fsS --max-time 8 https://api.ipify.org || hostname -I' },
  'vps-hostname': { desc:'Show hostname', cmd:'hostname -f 2>/dev/null || hostname' },
  'vps-kernel': { desc:'Show kernel version', cmd:'uname -r' },
  'vps-arch': { desc:'Show architecture', cmd:'uname -m' },
  'vps-processes': { desc:'List top processes', cmd:'ps aux --sort=-%cpu | head -n 16' },
  'vps-top': { desc:'Show live snapshot', cmd:'top -bn1 2>/dev/null | head -n 18 || ps aux | head -n 18' },
  'vps-services': { desc:'List running services', cmd:'systemctl list-units --type=service --state=running --no-pager 2>&1 | head -n 35 || service --status-all 2>&1 | head -n 35' },
  'vps-failed-services': { desc:'List failed services', cmd:'systemctl --failed --no-pager 2>&1 | head -n 30 || echo "systemd not available"' },
  'vps-users': { desc:'List logged-in users', cmd:'who' },
  'vps-who': { desc:'Show login sessions', cmd:'w' },
  'vps-time': { desc:'Show timezone', cmd:'timedatectl 2>&1 | head -n 18 || date' },
  'vps-date': { desc:'Show date/time', cmd:'date -Is' },
  'vps-dns': { desc:'Show DNS resolvers', cmd:'cat /etc/resolv.conf' },
  'vps-ports': { desc:'Show listening ports', cmd:'ss -tulpen 2>/dev/null | head -n 35 || netstat -tulpen 2>/dev/null | head -n 35' },
  'vps-firewall': { desc:'Show firewall status', cmd:'(ufw status verbose 2>/dev/null || true); (iptables -S 2>/dev/null | head -n 20 || true)' },
  'vps-inodes': { desc:'Show inode usage', cmd:'df -ih' },
  'vps-swap': { desc:'Show swap usage', cmd:'free -h; echo; swapon --show 2>/dev/null || true' },
  'vps-mounts': { desc:'Show mounted filesystems', cmd:'findmnt -rno TARGET,SOURCE,FSTYPE,OPTIONS 2>/dev/null | head -n 35 || mount | head -n 35' },
  'vps-virt': { desc:'Detect virtualization', cmd:'systemd-detect-virt 2>/dev/null || echo unknown; lscpu 2>/dev/null | grep -E "Architecture|Model name" | head -n 5' },
  'vps-java': { desc:'Check Java version', cmd:'java -version 2>&1 || echo Java-not-installed' },
  'vps-node': { desc:'Check Node.js version', cmd:'(node -v 2>/dev/null || echo Node.js-not-installed); (npm -v 2>/dev/null || true)' },
  'vps-python': { desc:'Check Python versions', cmd:'(python3 --version 2>&1 || true); (python --version 2>&1 || true)' },
  'vps-git': { desc:'Check Git version', cmd:'git --version 2>/dev/null || echo Git-not-installed' },
  'vps-nginx-status': { desc:'Check Nginx status', cmd:'systemctl is-active nginx 2>&1 || service nginx status 2>&1' },
  'vps-apache-status': { desc:'Check Apache status', cmd:'systemctl is-active apache2 2>&1 || service apache2 status 2>&1' },
  'vps-mysql-status': { desc:'Check MySQL status', cmd:'systemctl is-active mysql 2>&1 || service mysql status 2>&1' },
  'vps-postgres-status': { desc:'Check PostgreSQL status', cmd:'systemctl is-active postgresql 2>&1 || service postgresql status 2>&1' },
  'vps-redis-status': { desc:'Check Redis status', cmd:'systemctl is-active redis-server 2>&1 || service redis-server status 2>&1' },
  'vps-disk-usage': { desc:'Show largest dirs', cmd:'du -xhd1 / 2>/dev/null | sort -h | tail -n 12' },
  'vps-memory-detail': { desc:'Show memory stats', cmd:'cat /proc/meminfo | head -n 22' },
  'vps-cpu-info': { desc:'Show CPU details', cmd:'lscpu 2>/dev/null | head -n 22 || cat /proc/cpuinfo | head -n 30' },
  'vps-service-status': { desc:'Check service status', service:true, cmd:'status' },
  'vps-service-start': { desc:'Start service (staff)', service:true, staff:true, cmd:'start' },
  'vps-service-stop': { desc:'Stop service (staff)', service:true, staff:true, cmd:'stop' },
  'vps-service-restart': { desc:'Restart service (staff)', service:true, staff:true, cmd:'restart' },
  'vps-log': { desc:'Read service logs', service:true, cmd:'logs' },
  'vps-update': { desc:'Refresh apt lists (staff)', staff:true, cmd:'apt-get update' },
  'vps-upgrade': { desc:'Upgrade packages (staff)', staff:true, cmd:'apt-get upgrade -y' },
  'vps-clean': { desc:'Clean apt cache (staff)', staff:true, cmd:'apt-get autoremove -y && apt-get clean' },
  'vps-reboot': { desc:'Reboot VPS (owner/admin)', staff:true, reboot:true, cmd:'reboot' },
  'vps-ping': { desc:'Ping a host', ping:true, cmd:'ping' },
  'vps-traceroute': { desc:'Trace route', ping:true, cmd:'trace' }
};

const opDefs = Object.entries(OPS).map(([name, op]) => {
  const b = new SlashCommandBuilder().setName(name).setDescription(op.desc)
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true));
  if (op.service) b.addStringOption(o => o.setName('service').setDescription('Service name').setRequired(true));
  if (op.ping) b.addStringOption(o => o.setName('host').setDescription('Hostname or IP').setRequired(true));
  if (op.reboot) b.addStringOption(o => o.setName('confirm').setDescription('Type REBOOT').setRequired(true));
  return b;
});

const commandDefs = [
  new SlashCommandBuilder().setName('ping').setDescription('Check latency'),
  new SlashCommandBuilder().setName('help').setDescription('Show commands'),
  new SlashCommandBuilder().setName('vps-add').setDescription('Register VPS')
    .addStringOption(o => o.setName('id').setDescription('Unique ID').setRequired(true))
    .addStringOption(o => o.setName('host').setDescription('Hostname/IP').setRequired(true))
    .addIntegerOption(o => o.setName('port').setDescription('SSH port (22)').setMinValue(1).setMaxValue(65535))
    .addStringOption(o => o.setName('username').setDescription('SSH user').setRequired(true))
    .addStringOption(o => o.setName('key-path').setDescription('Private key path').setRequired(true))
    .addStringOption(o => o.setName('label').setDescription('Label').setRequired(true)),
  new SlashCommandBuilder().setName('vps-list').setDescription('List your VPS'),
  new SlashCommandBuilder().setName('vps-info').setDescription('VPS system info')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true)),
  new SlashCommandBuilder().setName('vps-assign').setDescription('Assign VPS')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true))
    .addUserOption(o => o.setName('user').setDescription('User').setRequired(true)),
  new SlashCommandBuilder().setName('vps-unassign').setDescription('Revoke access')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true))
    .addUserOption(o => o.setName('user').setDescription('User').setRequired(true)),
  new SlashCommandBuilder().setName('vps-remove').setDescription('Remove record')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true)),
  new SlashCommandBuilder().setName('sshx').setDescription('Create SSHX terminal')
    .addStringOption(o => o.setName('id').setDescription('VPS ID').setRequired(true))
].concat(opDefs).map(c => c.toJSON());

async function getClientId(token) {
  return new Promise((resolve, reject) => {
    const req = https.get('https://discord.com/api/v10/users/@me', { headers: { Authorization: `Bot ${token}` } }, res => {
      let data = ''; res.on('data', d => data += d);
      res.on('end', () => { try { const j = JSON.parse(data); j.id ? resolve(j.id) : reject(new Error('Invalid Token')); } catch (e) { reject(e); } });
    });
    req.on('error', reject);
  });
}

async function registerCommands(token, clientId) {
  const rest = new REST({ version: '10' }).setToken(token);
  await rest.put(Routes.applicationCommands(clientId), { body: commandDefs });
  console.log('Slash commands registered.');
}

const bot = new Client({ intents: [GatewayIntentBits.Guilds] });
const sessions = new Map();

bot.once(Events.ClientReady, c => console.log(`ALOOZ Bot online: ${c.user.tag}`));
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
    if (name === 'help') return i.reply({ content: '**ALOOZ HOSTING**\n' + Object.keys(OPS).map(x => '`/' + x + '`').join(', '), ephemeral: true });
    if (['vps-add','vps-assign','vps-unassign','vps-remove'].includes(name) && !isStaff(uid)) return fail('Owner/Admin only.');

    if (name === 'vps-add') {
      const id = i.options.getString('id').trim(), host = i.options.getString('host').trim();
      const username = i.options.getString('username').trim(), keyPath = path.resolve(i.options.getString('key-path').trim());
      const label = i.options.getString('label').trim().slice(0, 80), port = i.options.getInteger('port') || 22;
      if (!validId(id) || !validHost(host)) throw new Error('Invalid ID or Host.');
      if (!/^[a-z_][a-z0-9_-]{0,31}$/i.test(username)) throw new Error('Invalid username.');
      if (!fs.existsSync(keyPath) || !fs.statSync(keyPath).isFile()) throw new Error('Key file not found.');
      const server = { id, host, port, username, keyPath, label, users: [], createdBy: uid };
      const conn = await sshConnect(server); conn.end();
      const db = dbRead();
      if (db.servers.some(s => s.id === id)) throw new Error('ID exists.');
      db.servers.push(server); dbWrite(db); audit(uid, 'vps-add', id);
      return i.reply({ content: `✅ Added **${label}** (\`${id}\`).`, ephemeral: true });
    }
    if (name === 'vps-list') {
      const items = dbRead().servers.filter(s => canUse(s, uid));
      return i.reply({ content: items.length ? items.map(s => `• **${s.label}** — \`${s.id}\` — \`${s.host}:${s.port}\``).join('\n') : 'No VPS.', ephemeral: true });
    }
    if (name === 'vps-info') {
      await i.deferReply({ ephemeral: true });
      const s = getServer(i.options.getString('id'));
      if (!s || !canUse(s, uid)) throw new Error('No access.');
      const cmd = "hostname; . /etc/os-release 2>/dev/null; echo $PRETTY_NAME; uname -r; uptime -p 2>/dev/null; free -h | awk '/Mem:/ {print $3 \"/\" $2}'; df -h / | awk 'NR==2 {print $3 \"/\" $2}'";
      const r = await sshExec(s, cmd);
      return i.editReply({ embeds: [new EmbedBuilder().setTitle(`🖥️ ${s.label}`).setDescription('```text\n' + r.stdout.slice(0, 1700) + '\n```').setColor(0x5865F2)] });
    }
    if (name === 'vps-assign' || name === 'vps-unassign') {
      const id = i.options.getString('id'), user = i.options.getUser('user');
      const db = dbRead(), s = db.servers.find(x => x.id === id);
      if (!s) throw new Error('Not found.');
      s.users = s.users || [];
      if (name === 'vps-assign' && !s.users.includes(user.id)) s.users.push(user.id);
      if (name === 'vps-unassign') s.users = s.users.filter(x => x !== user.id);
      dbWrite(db); audit(uid, name, `${id}->${user.id}`);
      return i.reply({ content: `✅ ${name === 'vps-assign' ? 'Assigned' : 'Revoked'} <@${user.id}> on \`${id}\`.`, ephemeral: true, allowedMentions: { users: [user.id] } });
    }
    if (name === 'vps-remove') {
      const id = i.options.getString('id'), db = dbRead();
      const before = db.servers.length; db.servers = db.servers.filter(s => s.id !== id);
      if (before === db.servers.length) throw new Error('Not found.');
      dbWrite(db); audit(uid, 'vps-remove', id);
      return i.reply({ content: `✅ Removed \`${id}\`.`, ephemeral: true });
    }
    if (name === 'sshx') {
      await i.deferReply({ ephemeral: true });
      const s = getServer(i.options.getString('id'));
      if (!s || !canUse(s, uid)) throw new Error('No access.');
      const session = await startSSHX(s);
      const key = `${uid}:${s.id}:${Date.now()}`;
      sessions.set(key, { userId: uid, conn: session.conn, stream: session.stream });
      return i.editReply({ content: `🔐 **SSHX**: ${session.url}` });
    }
    if (OPS[name]) {
      const op = OPS[name], s = getServer(i.options.getString('id'));
      if (!s || !canUse(s, uid)) throw new Error('No access.');
      if (op.staff && !isStaff(uid)) throw new Error('Staff only.');
      let command = op.cmd;
      if (op.service) {
        const service = i.options.getString('service').trim();
        if (!/^[A-Za-z0-9_.@-]{1,80}$/.test(service)) throw new Error('Invalid service.');
        if (op.cmd === 'logs') command = `journalctl -u '${service}' -n 35 --no-pager 2>&1 || tail -n 35 /var/log/syslog`;
        else command = `systemctl ${op.cmd} '${service}' 2>&1 || service '${service}' ${op.cmd} 2>&1`;
      }
      if (op.ping) {
        const host = i.options.getString('host').trim();
        command = op.cmd === 'ping' ? `ping -c 4 -W 2 '${host}'` : `(traceroute -m 12 -w 1 '${host}' 2>&1 || tracepath -m 12 '${host}' 2>&1)`;
      }
      if (op.reboot && i.options.getString('confirm') !== 'REBOOT') throw new Error('Type REBOOT.');
      await i.deferReply({ ephemeral: true });
      const r = await sshExec(s, command);
      return i.editReply({ embeds: [new EmbedBuilder().setTitle(`ALOOZ • ${name}`).setDescription('```text\n' + (r.stdout || r.stderr || '(no output)').slice(0, 1750) + '\n```').setColor(r.code === 0 ? 0x2ECC71 : 0xE67E22)] });
    }
  } catch (e) {
    console.error(e);
    return fail(e.message || 'Error.');
  }
});

(async () => {
  try {
    const clientId = await getClientId(CFG.token);
    await registerCommands(CFG.token, clientId);
    await bot.login(CFG.token);
  } catch (err) { console.error('Startup failed:', err); process.exit(1); }
})();

process.on('SIGINT', () => process.exit(0));
process.on('SIGTERM', () => process.exit(0));

//__ALOOZ_BOT_SOURCE_END__
ALOOZ_BOT_SOURCE

chown aloozbot:aloozbot "$APP_DIR/bot.js"; chmod 640 "$APP_DIR/bot.js"
node --check "$APP_DIR/bot.js" || { echo -e "\033[91m❌ Syntax error!\033[0m"; exit 1; }

echo -e "\033[93m[4/5] Configuring Environment & Dependencies...\033[0m"
cat > "$APP_DIR/.env" <<EOF
DISCORD_TOKEN=$BOT_TOKEN
OWNER_ID=$OWNER_ID
DATA_FILE=./data/database.json
SSH_READY_TIMEOUT_MS=20000
SSH_COMMAND_TIMEOUT_MS=30000
SSHX_INSTALL_TIMEOUT_MS=120000
MAX_SSHX_SESSIONS_PER_USER=2
EOF
chmod 600 "$APP_DIR/.env"; chown aloozbot:aloozbot "$APP_DIR/.env"

cat > "$APP_DIR/package.json" <<'EOF'
{"name":"alooz-vps-deploy-bot","version":"1.0.0","private":true,"main":"bot.js","engines":{"node":">=20"},"dependencies":{"discord.js":"^14.27.0","dotenv":"^16.4.7","ssh2":"^1.16.0"}}
EOF
chown aloozbot:aloozbot "$APP_DIR/package.json"
cd "$APP_DIR"
runuser -u aloozbot -- npm install --omit=dev >/dev/null 2>&1 || { echo -e "\033[91m❌ NPM Install failed!\033[0m"; exit 1; }

echo -e "\033[93m[5/5] Setting up Service & Panel (Non-Systemd)...\033[0m"

# Create Start/Stop Scripts
cat > /usr/local/bin/alooz-start <<'START'
#!/bin/bash
cd /opt/alooz-vps-deploy-bot
nohup runuser -u aloozbot -- /usr/bin/node bot.js > bot.log 2>&1 &
echo $! > /opt/alooz-vps-deploy-bot/bot.pid
echo "Bot started (PID: $(cat /opt/alooz-vps-deploy-bot/bot.pid))"
START
chmod +x /usr/local/bin/alooz-start

cat > /usr/local/bin/alooz-stop <<'STOP'
#!/bin/bash
if [ -f /opt/alooz-vps-deploy-bot/bot.pid ]; then
  kill $(cat /opt/alooz-vps-deploy-bot/bot.pid) 2>/dev/null || true
  rm -f /opt/alooz-vps-deploy-bot/bot.pid
  echo "Bot stopped."
else
  echo "Bot not running (no PID file)."
fi
STOP
chmod +x /usr/local/bin/alooz-stop

# Add Cronjob for auto-restart (check every 5 mins)
(crontab -l 2>/dev/null || true; echo "*/5 * * * * pgrep -f 'alooz-vps-deploy-bot/bot.js' >/dev/null || /usr/local/bin/alooz-start") | crontab -
service cron restart >/dev/null 2>&1 || /etc/init.d/cron restart >/dev/null 2>&1 || true

# Management Panel
cat > /usr/local/bin/alooz-panel <<'PANEL'
#!/usr/bin/env bash
APP_DIR="/opt/alooz-vps-deploy-bot"
ENV_FILE="$APP_DIR/.env"
INSTALLER_URL="__INSTALLER_URL__"

need_root() { [[ $EUID -eq 0 ]] || { echo 'Run: sudo alooz-panel'; exit 1; }; }
pause() { echo; read -rp 'Press Enter to continue...' _; }

while true; do
  clear 2>/dev/null || true
  printf '\033[96m'
  echo '=========================================='
  echo '       A L O O Z   H O S T I N G'
  echo '=========================================='
  printf '\033[0m'
  echo ' [1] Reset Owner ID & Bot Token'
  echo ' [2] Bot Status'
  echo ' [3] Restart Bot'
  echo ' [4] Update Bot'
  echo ' [5] Uninstall Full System'
  echo ' [0] Exit'
  echo '=========================================='
  read -rp 'Select option: ' choice
  case "$choice" in
    1)
      need_root
      read -rsp 'New Discord Bot Token: ' token; echo
      read -rp 'New Owner Discord User ID: ' owner
      if [[ -z "$token" || ! "$owner" =~ ^[0-9]{17,20}$ ]]; then echo 'Invalid.'; pause; continue; fi
      python3 - "$ENV_FILE" "$token" "$owner" <<'PYENV'
import sys
p, token, owner = sys.argv[1:]
lines=open(p,encoding='utf-8').read().splitlines()
vals={'DISCORD_TOKEN':token,'OWNER_ID':owner}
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
      chmod 600 "$ENV_FILE"; chown aloozbot:aloozbot "$ENV_FILE"
      /usr/local/bin/alooz-stop >/dev/null 2>&1; /usr/local/bin/alooz-start
      echo -e "\033[92m✅ Credentials updated; bot restarted.\033[0m"
      pause
      ;;
    2)
      if pgrep -f 'alooz-vps-deploy-bot/bot.js' >/dev/null; then
        echo -e "\033[92m✅ Bot is RUNNING (PID: $(pgrep -f 'alooz-vps-deploy-bot/bot.js'))\033[0m"
        echo "--- Last 15 log lines ---"
        tail -n 15 "$APP_DIR/bot.log" 2>/dev/null || echo "No log file found."
      else
        echo -e "\033[91m❌ Bot is STOPPED.\033[0m"
      fi
      pause
      ;;
    3)
      need_root
      /usr/local/bin/alooz-stop >/dev/null 2>&1
      /usr/local/bin/alooz-start
      echo -e "\033[92m✅ Bot Restarted.\033[0m"
      pause
      ;;
    4)
      need_root
      echo 'Fetching latest update...'
      tmp="$APP_DIR/installer-update.sh"
      curl -fsSL --retry 3 "$INSTALLER_URL" -o "$tmp"
      newbot="$APP_DIR/bot.js.new"
      awk '/^\/\/__ALOOZ_BOT_SOURCE_START__$/{copy=1;next}/^\/\/__ALOOZ_BOT_SOURCE_END__$/{copy=0}copy' "$tmp" > "$newbot"
      rm -f "$tmp"
      if [[ ! -s "$newbot" ]]; then rm -f "$newbot"; echo 'Could not extract bot source.'; pause; continue; fi
      node --check "$newbot"
      chown aloozbot:aloozbot "$newbot"; chmod 640 "$newbot"; mv "$newbot" "$APP_DIR/bot.js"
      cd "$APP_DIR"; runuser -u aloozbot -- npm install --omit=dev >/dev/null 2>&1
      /usr/local/bin/alooz-stop >/dev/null 2>&1; /usr/local/bin/alooz-start
      echo -e "\033[92m✅ Bot updated.\033[0m"
      pause
      ;;
    5)
      need_root
      echo -e "\033[91mWARNING: This will permanently delete the bot, database, and tokens.\033[0m"
      read -rp 'Type DELETE ALOOZ to confirm: ' confirm
      if [[ "$confirm" == 'DELETE ALOOZ' ]]; then
        /usr/local/bin/alooz-stop >/dev/null 2>&1
        crontab -l 2>/dev/null | grep -v '/usr/local/bin/alooz-start' | crontab -
        rm -f /usr/local/bin/alooz-start /usr/local/bin/alooz-stop /usr/local/bin/alooz-panel
        rm -rf "$APP_DIR"
        echo -e "\033[92m✅ ALOOZ VPS Deploy Bot completely removed.\033[0m"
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

# Start the bot for the first time
/usr/local/bin/alooz-start

echo -e "\n\033[92m✓ ALOOZ HOSTING INSTALLED SUCCESSFULLY!\033[0m"
echo -e "Launching Management Panel in 2 seconds..."
sleep 2
exec alooz-panel