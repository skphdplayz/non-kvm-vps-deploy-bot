#!/usr/bin/env node
"use strict";

/*
 * ALOOZ HOSTING VPS DEPLOY BOT
 * 59 VPS Management Commands
 * Debian / Ubuntu
 * Owner-only command access
 */

const fs = require("fs");
const os = require("os");
const { execFile } = require("child_process");

const {
    Client,
    GatewayIntentBits,
    REST,
    Routes,
    SlashCommandBuilder
} = require("discord.js");

const CONFIG_FILE = "./config.json";

if (!fs.existsSync(CONFIG_FILE)) {
    console.error("ALOOZ HOSTING: config.json not found!");
    process.exit(1);
}

const CONFIG = JSON.parse(fs.readFileSync(CONFIG_FILE, "utf8"));

const TOKEN = CONFIG.token;
const OWNER_ID = String(CONFIG.ownerId);
const APP_ID = CONFIG.applicationId;
const GUILD_ID = CONFIG.guildId || "";

if (!TOKEN || !OWNER_ID || !APP_ID) {
    console.error("Missing Discord configuration!");
    process.exit(1);
}

const client = new Client({
    intents: [GatewayIntentBits.Guilds]
});

const MAX_OUTPUT = 1750;

function execute(file, args = [], timeout = 20000) {
    return new Promise(resolve => {
        execFile(
            file,
            args,
            {
                timeout,
                maxBuffer: 1024 * 1024,
                env: {
                    ...process.env,
                    LANG: "C"
                }
            },
            (error, stdout, stderr) => {
                const output =
                    stdout ||
                    stderr ||
                    (error ? error.message : "Completed.");

                resolve({
                    success: !error,
                    output: String(output).slice(0, MAX_OUTPUT)
                });
            }
        );
    });
}

function command(name, description, handler, options = []) {
    return {
        name,
        description,
        handler,
        options
    };
}

const commands = [

    // GENERAL

    command("help", "Show all VPS commands", async () =>
        commands.map(c => `/${c.name} - ${c.description}`).join("\n")
    ),

    command("ping", "Check bot latency", async () =>
        `Pong! ${client.ws.ping}ms`
    ),

    command("uptime", "Show VPS uptime", async () =>
        (await execute("uptime", ["-p"])).output
    ),

    command("hostname", "Show VPS hostname", async () =>
        (await execute("hostname", ["-f"])).output
    ),

    command("os", "Show operating system", async () =>
        (await execute("bash", ["-lc", "cat /etc/os-release"])).output
    ),

    command("kernel", "Show Linux kernel", async () =>
        (await execute("uname", ["-a"])).output
    ),

    command("arch", "Show CPU architecture", async () =>
        (await execute("uname", ["-m"])).output
    ),

    // CPU AND MEMORY

    command("cpu", "Show CPU information", async () =>
        (await execute("bash", ["-lc", "lscpu | head -20"])).output
    ),

    command("ram", "Show RAM usage", async () =>
        (await execute("free", ["-h"])).output
    ),

    command("disk", "Show disk usage", async () =>
        (await execute("df", ["-hT"])).output
    ),

    command("inodes", "Show inode usage", async () =>
        (await execute("df", ["-ih"])).output
    ),

    command("load", "Show system load", async () =>
        (await execute("cat", ["/proc/loadavg"])).output
    ),

    command("processes", "Show CPU processes", async () =>
        (await execute("bash", [
            "-lc",
            "ps aux --sort=-%cpu | head -15"
        ])).output
    ),

    command("topmem", "Show memory processes", async () =>
        (await execute("bash", [
            "-lc",
            "ps aux --sort=-%mem | head -15"
        ])).output
    ),

    command("swap", "Show swap information", async () =>
        (await execute("swapon", ["--show"])).output
    ),

    command("memorydetail", "Show detailed RAM information", async () =>
        (await execute("bash", [
            "-lc",
            "grep -E 'MemTotal|MemAvailable|SwapTotal|SwapFree' /proc/meminfo"
        ])).output
    ),

    command("cpuusage", "Show CPU usage", async () =>
        (await execute("top", ["-bn1"])).output
    ),

    // NETWORK

    command("ip", "Show IP addresses", async () =>
        (await execute("ip", ["-brief", "address"])).output
    ),

    command("routes", "Show network routes", async () =>
        (await execute("ip", ["route"])).output
    ),

    command("ports", "Show listening ports", async () =>
        (await execute("ss", ["-tulpen"])).output
    ),

    command("dns", "Show DNS configuration", async () =>
        (await execute("cat", ["/etc/resolv.conf"])).output
    ),

    command("pinghost", "Ping a hostname or IP", async interaction => {
        const host = interaction.options.getString("host");

        if (!/^[a-zA-Z0-9.-]+$/.test(host)) {
            return "Invalid hostname.";
        }

        return (await execute("ping", [
            "-c", "4",
            "-W", "2",
            host
        ])).output;
    }, [
        {
            name: "host",
            description: "Hostname or IP",
            type: "string",
            required: true
        }
    ]),

    command("netstats", "Show network statistics", async () =>
        (await execute("ip", ["-s", "link"])).output
    ),

    command("arp", "Show ARP table", async () =>
        (await execute("ip", ["neigh"])).output
    ),

    command("hosts", "Show hosts configuration", async () =>
        (await execute("cat", ["/etc/hosts"])).output
    ),

    // SERVICES

    command("services", "List running services", async () =>
        (await execute("systemctl", [
            "--no-pager",
            "--type=service",
            "--state=running"
        ])).output
    ),

    command("failed", "Show failed services", async () =>
        (await execute("systemctl", [
            "--no-pager",
            "--failed"
        ])).output
    ),

    command("service", "Check service status", async interaction =>
        (await execute("systemctl", [
            "status",
            "--no-pager",
            interaction.options.getString("name")
        ])).output,
    [
        {
            name: "name",
            description: "Service name",
            type: "string",
            required: true
        }
    ]),

    command("restartservice", "Restart a service", async interaction =>
        (await execute("systemctl", [
            "restart",
            interaction.options.getString("name")
        ])).output,
    [
        {
            name: "name",
            description: "Service name",
            type: "string",
            required: true
        }
    ]),

    command("startservice", "Start a service", async interaction =>
        (await execute("systemctl", [
            "start",
            interaction.options.getString("name")
        ])).output,
    [
        {
            name: "name",
            description: "Service name",
            type: "string",
            required: true
        }
    ]),

    command("stopservice", "Stop a service", async interaction =>
        (await execute("systemctl", [
            "stop",
            interaction.options.getString("name")
        ])).output,
    [
        {
            name: "name",
            description: "Service name",
            type: "string",
            required: true
        }
    ]),

    command("journal", "Show service logs", async interaction =>
        (await execute("journalctl", [
            "-u",
            interaction.options.getString("name"),
            "-n", "35",
            "--no-pager"
        ])).output,
    [
        {
            name: "name",
            description: "Service name",
            type: "string",
            required: true
        }
    ]),

    // PACKAGE MANAGEMENT

    command("aptupdate", "Update APT package lists", async () =>
        (await execute("apt-get", ["update"], 120000)).output
    ),

    command("aptupgrade", "Upgrade system packages", async () =>
        (await execute("apt-get", ["upgrade", "-y"], 180000)).output
    ),

    command("updates", "Check available updates", async () =>
        (await execute("bash", [
            "-lc",
            "apt-get -s upgrade | tail -20"
        ])).output
    ),

    command("pkginstall", "Install an APT package", async interaction => {
        const pkg = interaction.options.getString("package");

        if (!/^[a-zA-Z0-9.+-]{1,80}$/.test(pkg)) {
            return "Invalid package name.";
        }

        return (await execute("apt-get", [
            "install", "-y", pkg
        ], 120000)).output;
    }, [
        {
            name: "package",
            description: "Package name",
            type: "string",
            required: true
        }
    ]),

    command("pkgremove", "Remove an APT package", async interaction => {
        const pkg = interaction.options.getString("package");

        if (!/^[a-zA-Z0-9.+-]{1,80}$/.test(pkg)) {
            return "Invalid package name.";
        }

        return (await execute("apt-get", [
            "remove", "-y", pkg
        ], 120000)).output;
    }, [
        {
            name: "package",
            description: "Package name",
            type: "string",
            required: true
        }
    ]),

    // SECURITY

    command("firewall", "Show firewall status", async () =>
        (await execute("ufw", ["status", "verbose"])).output
    ),

    command("firewallenable", "Enable UFW firewall", async interaction => {
        if (interaction.options.getString("confirm") !== "ENABLE") {
            return "Type ENABLE to confirm.";
        }

        return (await execute("ufw", [
            "--force", "enable"
        ])).output;
    }, [
        {
            name: "confirm",
            description: "Type ENABLE",
            type: "string",
            required: true
        }
    ]),

    command("firewalldisable", "Disable UFW firewall", async interaction => {
        if (interaction.options.getString("confirm") !== "DISABLE") {
            return "Type DISABLE to confirm.";
        }

        return (await execute("ufw", [
            "--force", "disable"
        ])).output;
    }, [
        {
            name: "confirm",
            description: "Type DISABLE",
            type: "string",
            required: true
        }
    ]),

    // VIRTUALIZATION

    command("dockerstatus", "Check Docker status", async () =>
        (await execute("bash", [
            "-lc",
            "docker version 2>&1 | head -15"
        ])).output
    ),

    command("virtualization", "Detect VPS virtualization", async () =>
        (await execute("bash", [
            "-lc",
            "systemd-detect-virt; echo '---'; cat /proc/1/cgroup"
        ])).output
    ),

    // USERS

    command("userslist", "List system users", async () =>
        (await execute("bash", [
            "-lc",
            "getent passwd | cut -d: -f1,3,6 | tail -30"
        ])).output
    ),

    command("groups", "Show current user groups", async () =>
        (await execute("id", [])).output
    ),

    command("users", "Show logged-in users", async () =>
        (await execute("who", [])).output
    ),

    command("sessions", "Show login sessions", async () =>
        (await execute("w", [])).output
    ),

    // STORAGE

    command("mounts", "Show mounted filesystems", async () =>
        (await execute("findmnt", ["-D"])).output
    ),

    command("blockdevices", "Show block devices", async () =>
        (await execute("lsblk", [
            "-o",
            "NAME,SIZE,TYPE,FSTYPE,MOUNTPOINTS"
        ])).output
    ),

    command("diskio", "Show disk I/O information", async () =>
        (await execute("bash", [
            "-lc",
            "cat /proc/diskstats | head -15"
        ])).output
    ),

    // SYSTEM INFORMATION

    command("cron", "Show cron jobs", async () =>
        (await execute("crontab", ["-l"])).output
    ),

    command("timedate", "Show server time", async () =>
        (await execute("timedatectl", ["status"])).output
    ),

    command("hostnamectl", "Show hostname details", async () =>
        (await execute("hostnamectl", ["status"])).output
    ),

    command("limits", "Show system limits", async () =>
        (await execute("bash", ["-lc", "ulimit -a"])).output
    ),

    command("envinfo", "Show bot runtime information", async () =>
        `Node: ${process.version}\nPlatform: ${os.platform()}\nKernel: ${os.release()}\nPID: ${process.pid}`
    ),

    command("resource", "Show complete VPS resources", async () =>
        (await execute("bash", [
            "-lc",
            "echo 'CPU'; nproc; echo 'RAM'; free -h; echo 'DISK'; df -h /; echo 'LOAD'; uptime"
        ])).output
    ),

    command("botstatus", "Show Discord bot status", async () =>
        `Online\nServers: ${client.guilds.cache.size}\nPing: ${client.ws.ping}ms\nUptime: ${Math.floor(process.uptime())} seconds`
    ),

    command("reboot", "Reboot VPS with confirmation", async interaction => {
        if (interaction.options.getString("confirm") !== "REBOOT") {
            return "Type REBOOT to confirm.";
        }

        setTimeout(() => {
            execute("systemctl", ["reboot"]);
        }, 1000);

        return "VPS reboot requested.";
    }, [
        {
            name: "confirm",
            description: "Type REBOOT",
            type: "string",
            required: true
        }
    ]),

    command("trace", "Run network traceroute", async interaction => {
        const host = interaction.options.getString("host");

        if (!/^[a-zA-Z0-9.-]+$/.test(host)) {
            return "Invalid hostname.";
        }

        const available = await execute("bash", [
            "-lc",
            "command -v traceroute || command -v tracepath"
        ]);

        const tool = available.output.trim();

        if (!tool || tool.startsWith("Command")) {
            return "Traceroute is not installed.";
        }

        return (await execute(tool, [
            "-m", "12", host
        ], 30000)).output;
    }, [
        {
            name: "host",
            description: "Hostname or IP",
            type: "string",
            required: true
        }
    ]),

    command("clearcache", "Clear filesystem cache", async interaction => {
        if (interaction.options.getString("confirm") !== "CLEAR") {
            return "Type CLEAR to confirm.";
        }

        return (await execute("bash", [
            "-lc",
            "sync && echo 3 > /proc/sys/vm/drop_caches"
        ])).output;
    }, [
        {
            name: "confirm",
            description: "Type CLEAR",
            type: "string",
            required: true
        }
    ])

];

// REGISTER SLASH COMMANDS

function buildSlashCommands() {
    return commands.map(cmd => {
        const builder = new SlashCommandBuilder()
            .setName(cmd.name)
            .setDescription(cmd.description.slice(0, 100));

        for (const option of cmd.options) {
            if (option.type === "string") {
                builder.addStringOption(opt =>
                    opt
                        .setName(option.name)
                        .setDescription(option.description)
                        .setRequired(option.required)
                );
            }
        }

        return builder.toJSON();
    });
}

async function registerCommands() {
    const rest = new REST({ version: "10" }).setToken(TOKEN);

    const route = GUILD_ID
        ? Routes.applicationGuildCommands(APP_ID, GUILD_ID)
        : Routes.applicationCommands(APP_ID);

    await rest.put(route, {
        body: buildSlashCommands()
    });

    console.log("ALOOZ HOSTING: Slash commands registered.");
}

// BOT READY

client.once("ready", () => {
    console.log(`
    ╔══════════════════════════════════╗
    ║          ALOOZ HOSTING           ║
    ║          BOT ONLINE              ║
    ╚══════════════════════════════════╝
    `);

    console.log(`Logged in as ${client.user.tag}`);
    console.log(`Total commands: ${commands.length}`);
});

// INTERACTIONS

client.on("interactionCreate", async interaction => {

    if (!interaction.isChatInputCommand()) return;

    if (interaction.user.id !== OWNER_ID) {
        return interaction.reply({
            content: "Access denied. Owner only.",
            ephemeral: true
        });
    }

    const selected = commands.find(
        item => item.name === interaction.commandName
    );

    if (!selected) {
        return interaction.reply({
            content: "Unknown command.",
            ephemeral: true
        });
    }

    await interaction.deferReply({
        ephemeral: true
    });

    try {
        const result = await selected.handler(interaction);

        await interaction.editReply(
            `**ALOOZ HOSTING | /${selected.name}**\n` +
            "```text\n" +
            String(result || "Completed.").slice(0, MAX_OUTPUT) +
            "\n```"
        );

    } catch (error) {

        console.error(error);

        await interaction.editReply(
            `Operation failed: ${String(error.message || error).slice(0, 500)}`
        );
    }
});

// START BOT

async function start() {
    try {
        console.log("Starting ALOOZ HOSTING...");

        await registerCommands();

        await client.login(TOKEN);

    } catch (error) {
        console.error("Bot startup failed:", error);
        process.exit(1);
    }
}

start();