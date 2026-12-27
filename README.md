**English** | [Русский](README.ru.md)

![AUTO-VPS-VPN](docs/assets/banner.svg)

# auto-vps-vpn
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![smoke](https://github.com/stopcrim007-dot/auto-vps-vpn/actions/workflows/smoke.yml/badge.svg)](https://github.com/stopcrim007-dot/auto-vps-vpn/actions/workflows/smoke.yml)
[![Bash](https://img.shields.io/badge/language-Bash-4EAA25.svg)](deploy.sh)
[![VLESS+REALITY & Hysteria 2](https://img.shields.io/badge/VLESS%2BREALITY_%26_Hysteria_2-2-blue.svg)](#)
[![Telegram: @aurora_devbot](https://img.shields.io/badge/Telegram-@aurora__devbot-2CA5E0)](https://t.me/aurora_devbot)

**One-command dual-stack VPN on your own VPS.** This script sets up two independent transports on a clean Ubuntu/Debian server—**Xray (VLESS + REALITY)** over TCP and **Hysteria 2** over QUIC/UDP—and returns ready-to-import client URIs for Desktop, Android, and Android TV.

> [!NOTE]
> **Why dual-stack?** ISPs filter traffic differently: some throttle or drop raw TCP, while leaving UDP/QUIC untouched. Relying on a single protocol is a coin toss. Running two independent stacks across different transport layers means if one gets blocked, the other keeps working. This isn't just theory—it has been battle-tested on hosting providers that geo-drop all incoming TCP while passing QUIC.

---

## Table of Contents

- [What Gets Deployed](#what-gets-deployed)
- [Requirements](#requirements)
- [Quick Start](#quick-start)
- [deploy.sh Options](#deploysh-options)
- [How Deployment Works](#how-deployment-works)
- [Adding a New Device: add_user.sh](#adding-a-new-device-add_usersh)
- [Local Output Files](#local-output-files)
- [Client Import Guide](#client-import-guide)
- [Verification](#verification)
- [Security Model](#security-model)
- [Troubleshooting](#troubleshooting)
- [Project Structure](#project-structure)

---

## What Gets Deployed

| Stack | Transport | Best For |
|---|---|---|
| **Xray-core** — VLESS + REALITY, `xtls-rprx-vision` | TCP `:443`, SNI masquerading (default: `www.microsoft.com`) | Standard networks where TCP is unfiltered |
| **Hysteria 2** — QUIC, `salamander` obfs, masquerade-404 | UDP `:8443` | ISPs/networks blocking TCP while allowing UDP/QUIC |

Both stacks run simultaneously and independently: different protocols, different transports, different ports. A failure in one does not affect the other.

## Requirements

- **Local Machine:** `bash`, `ssh`, `scp`, `jq`, `openssl` — standard CLI tools.
- **VPS:** Clean Ubuntu 20.04+ / Debian 11+, SSH access as `root` (or a `sudo`-capable user—the script will interactively prompt for a one-shot sudo password if needed).
- **Available Server Ports:** TCP `443` and UDP `8443` (if occupied, the script will detect conflicts and suggest `--xray-port` / `--hy-port`).

## Quick Start

```bash
git clone https://github.com/stopcrim007-dot/auto-vps-vpn.git && cd auto-vps-vpn

./deploy.sh root@198.51.100.7                 # standard deployment
./deploy.sh admin@198.51.100.7 2222           # custom SSH port
./deploy.sh my-vps-alias                      # alias from ~/.ssh/config
./deploy.sh root@198.51.100.7 --sni www.microsoft.com --label my-vpn
./deploy.sh root@198.51.100.7 --no-obfs       # Hysteria without obfs
./deploy.sh root@198.51.100.7 --cf-token '<Cloudflare Tunnel token>' --cf-domain wst.example.com
                                               # + third CDN contour (Cloudflare Tunnel + wstunnel)
```

Generated URIs will appear in your terminal and inside `output/<host>/`, ready to import into your clients (see below).

## deploy.sh Options

| Option | Description |
|---|---|
| `--sni <domain>` | SNI for REALITY + Hysteria masquerade domain (default: `www.microsoft.com`) |
| `--xray-port N` | TCP port for Xray (default: `443`) |
| `--hy-port N` | UDP port for Hysteria 2 (default: `8443`) |
| `--no-obfs` | Disable `obfs=salamander` (for compatibility with older hy2 clients) |
| `--cf-token <token>` | Cloudflare Tunnel token: enables the third CDN contour (`wstunnel-cf` + `cloudflared`). Must be passed **together with** `--cf-domain` |
| `--cf-domain <domain>` | Public tunnel hostname for the contour (e.g. `wst.example.com`) — used in generated client artifacts |
| `--label <name>` | Profile tag in generated URIs (default: `auto_vps`) |
| `--force` | Bypass port conflict checks and non-standard OS warnings |
| `--dry-run [label]` | Full local generation of configs and URIs without SSH or system changes |

### Third CDN contour (`--cf-token` + `--cf-domain`)

Use it when the VPS public IP is unreachable from the client network (hosting geo-blocks or ISP DPI).
On the server it installs `wstunnel` and `cloudflared` and creates `wstunnel-cf.service`
(`ws://127.0.0.1:8466` — strictly loopback, `--restrict-to 127.0.0.1:22/443`, secret path
prefix `-r`). No new public UFW ports are opened: the tunnel is an outbound connection to
Cloudflare. The `ws_prefix` secret is generated once and kept in `state.json`.

```text
client → wss://<cf-domain>:443 (Cloudflare edge + ECH) → Cloudflare Tunnel
       → wstunnel-cf (127.0.0.1:8466) → VPS 127.0.0.1:443 (REALITY) → internet
```

`output/<host>/` then also contains `wstunnel-cmd.txt` (ready-to-run wstunnel client command
with ECH, DoH, `-P` prefix and connection pool) and `xray-client-failover.json` — a client
SOCKS5 `127.0.0.1:10808` config with three contours (`proxy-cf-ech` / `proxy-direct-tcp` /
`proxy-hysteria-udp`) and automatic selection of the lowest-latency one (`burstObservatory`
+ `leastPing`, fallback `proxy-cf-ech`). Without these flags `deploy.sh` behaves exactly as
before: two contours.

## How Deployment Works

1. **Reconnaissance.** Checks SSH and OS compatibility; lists all listening public TCP/UDP ports to map existing services (`sshd`, `wstunnel`, etc.).
2. **Packages & Tuning.** Runs `apt update`, installs dependencies, and enables TCP BBR (`fq` + `bbr`).
3. **Xray-core.** Installs the latest official build → generates UUID, x25519 keypair for REALITY, and `shortId` → writes config → validates via `xray run -test` → starts `xray` service.
4. **Hysteria 2.** Installs official binary → generates a 10-year self-signed ECDSA certificate → extracts `pinSHA256` fingerprint → generates random `auth` and `obfs` passwords → configures masquerade → starts `hysteria-server`.
5. **Lockout-Safe UFW.** Explicitly `allow`s all active SSH ports and all pre-existing listening public services (e.g., `wstunnel 7844/udp`), adds `443/tcp` and `8443/udp`, and only then runs `ufw enable`. Existing services remain uninterrupted.
6. **Third CDN contour (only with `--cf-token`).** Installs `wstunnel` and `cloudflared`, writes `wstunnel-cf.service` (listens strictly on `127.0.0.1:8466`), generates/reuses the secret `ws_prefix`, registers `cloudflared` with the token. Existing `443/tcp` and `8443/udp` UFW rules are left untouched.
7. **Artifact Retrieval.** Downloads client URIs and config backups to your local machine.

**Idempotency.** Secrets are stored on the server in `/root/autovpn/state.json`. Re-running `deploy.sh` will not regenerate existing credentials—UUIDs, keys, and passwords remain intact so active devices won't break. You can safely recreate local `output/*` folders at any time. **Binaries are not auto-updated:** re-running `deploy.sh` detects an existing Xray-core / Hysteria 2 installation and reuses it (the detected version is logged); the latest release is downloaded only on a fresh install. To upgrade, install a newer version on the server first — the script will keep it (for Xray you can also point at a specific binary via `AUTOTP_XRAY_BIN`).

## Adding a New Device: add_user.sh

```bash
./add_user.sh root@198.51.100.7 "Phone-Samsung"
./add_user.sh my-vps-alias "Vivo-TV" 2222
```

- Generates a new UUID and appends it to Xray's `clients`: backs up `config.json`, validates with `xray run -test`, **rolls back automatically on any error**, and restarts the service.
- Logs devices in `/root/autovpn/users.json`.
- Hysteria 2 uses a single shared `auth` password—the new device receives a working hy2 URI with its custom label.
- Outputs to `output/<host>-<label>/` with all URIs and updated server configs.

> [!WARNING]
> **Hysteria 2 revocation caveat:** unlike Xray, revoking a single device's access in Hysteria 2 requires changing the shared `auth` password for all devices.

## Local Output Files

```text
output/<host>/
├── links.txt                 # all URIs with client import notes
├── vless.txt                 # vless://... (REALITY)
├── hysteria2-singbox.txt     # hy2: obfs + insecure + pinSHA256 → sing-box/NekoBox/Hiddify
├── hysteria2-v2rayng.txt     # hy2: obfs + insecure, no pinSHA256 → v2rayNG
├── hysteria2-clean.txt       # hy2 without obfs/insecure (only works with --no-obfs)
├── wstunnel-cmd.txt          # only with --cf-token/--cf-domain: ready-to-run wstunnel client command
├── xray-client-failover.json # only with --cf-token/--cf-domain: 3-contour failover, SOCKS5 10808
├── info.txt                  # versions, ports, preserved UFW rules
├── server-configs/
│   ├── xray-config.json      # server config backup (contains private key!)
│   └── hy2-config.yaml       # server config backup (contains passwords!)
└── deploy-*.log              # full deployment log
```

All `output/` files are locked down with `chmod 600/700` and excluded via `.gitignore` so secrets never leak into version control.

## Client Import Guide

### Desktop (Windows / Linux)
- **v2rayN** — "New Server → VLESS", paste `vless.txt`.
- **Hiddify / sing-box / NekoBox** — import `hysteria2-singbox.txt`.

### Android
- **v2rayNG** — "+" → Import from clipboard → `vless.txt`; for Hysteria, use `hysteria2-v2rayng.txt`.
- **NekoBox / Hiddify** — `hysteria2-singbox.txt` (full URI with `pinSHA256`) and/or `vless.txt`.

### Android TV
- **XrayNG** (Android TV APK) — import `vless.txt` (primary recommended option for TV).
- **Hiddify / NekoBox (TV builds)** — `hysteria2-singbox.txt`.
- Tip: Send links to your TV via a messenger ("Open with…") or scan a terminal QR code: `qrencode -t ANSIUTF8 "$(cat vless.txt)"`.

## Verification

```bash
./tests/smoke.sh                    # syntax check + double dry-run (idempotency)
                                    # + add_user dry-run + config & URI validation
                                    # + dry-run with --cf-token/--cf-domain (wstunnel-cmd.txt,
                                    #   xray-client-failover.json, ws_prefix idempotency)
./deploy.sh --dry-run demo          # artifacts in output/dryrun-demo/ (TEST-NET-3 IP)
./deploy.sh --dry-run demo-cf --cf-token dummy_token --cf-domain wst.example.com
./add_user.sh --dry-run "TV-Philips" demo
```

The smoke test makes zero system changes and requires no remote server—`dry-run` uses the reserved `203.0.113.10` documentation IP.

## Security Model

- **REALITY (Xray)** — Masquerades the TLS handshake as a legitimate domain; without the private key, probes see a normal HTTPS visit.
- **Hysteria 2** — Uses QUIC with `salamander` obfuscation and masquerade-404; uses a 10-year self-signed ECDSA certificate verified via `pinSHA256`.
- `insecure=1` in hy2 URIs is **required** for self-signed certificates and remains secure because `pinSHA256` enforces certificate pinning *(except in the `v2rayNG` profile, as v2rayNG does not support pinning)*.
- **The "clean" hy2 URI** (without obfs/insecure) will not connect by default since `obfs=salamander` is active on the server; it is intended only for `--no-obfs` deployments (noted in `links.txt`).
- **Secret Storage:** Server-side in `/root/autovpn/` (`0700`), locally in `output/` (`0600`), and never tracked in git (`.gitignore`). This includes the CDN contour's `ws_prefix` — it acts as the password for connecting to `wstunnel-cf` and only ever lands in local artifacts.

## Troubleshooting

```bash
systemctl status xray hysteria-server ufw
journalctl -u xray -n 50 ; journalctl -u hysteria-server -n 50
ss -tlnp ; ss -ulnp ; ufw status verbose
```

Real-world scenario: If your ISP or host blocks TCP from your region, the Xray stack will go down while Hysteria (UDP) stays online—the core advantage of a dual-stack setup.
When both TCP and UDP to the VPS IP are blocked, the third path is the CDN contour: the client only sees plain HTTPS to Cloudflare (`--cf-token`/`--cf-domain`, see above).

## Project Structure

```text
auto-vps-vpn/
├── deploy.sh                  # local deployer (entry point)
├── add_user.sh                # add device script
├── scripts/
│   ├── lib_common.sh          # SSH helpers, output parsing, URI generation
│   └── server/
│       ├── setup_server.sh    # idempotent server setup (env AUTOVPN_*)
│       └── add_user_server.sh # UUID + backup + xray -test + rollback
├── tests/smoke.sh             # offline smoke tests
├── README.md
└── README.ru.md
```

~1,500 lines of pure Bash with zero external dependencies beyond standard Unix tools and official Xray/Hysteria installers.

## License

MIT.

---

## Aurora · Dev & R&D Ecosystem

Part of an integrated open-source stack for local LLM inference, hardware telemetry, and resilient self-hosted infrastructure by [@stopcrim007-dot](https://github.com/stopcrim007-dot):

- **[VegaPulse](https://github.com/stopcrim007-dot/VegaPulse)** — Custom C++20/HIP inference engine for dual AMD `gfx906` (`TP=2`, `PP=2`, DFlash-2 @ `45.19 tok/s`).
- **[strata-qwen4-gfx906-ubuntu26-guide](https://github.com/stopcrim007-dot/strata-qwen4-gfx906-ubuntu26-guide)** — Official Strata Manager runbook (PR #279) & benchmarks for `Qwen4-35B-A3B` on dual MI50 (`131K–1M` context).
- **[strata-gfx906-ubuntu26-guide](https://github.com/stopcrim007-dot/strata-gfx906-ubuntu26-guide)** — Baseline runbook for `Qwen3.8-Flash-Next` (`IQ3_XXS`, DFlash2) on `gfx906` + Ubuntu 26.04.
- **[pulsedash](https://github.com/stopcrim007-dot/pulsedash)** — Real-time operational telemetry dashboard (`TTFT`, HBM2 load, active agent logs) for local LLM nodes.
- **[aurora-gateway-oss](https://github.com/stopcrim007-dot/aurora-gateway-oss)** — Hardened async Python Telegram gateway with live GPU heartbeat showcase and failover egress.
- **[auto-vps-vpn](https://github.com/stopcrim007-dot/auto-vps-vpn)** — One-command dual-stack `VLESS+REALITY` + `Hysteria 2` deployment CLI with Cloudflare Tunnel failover.

**Live Station Telemetry & R&D Inquiries:** [@aurora_devbot](https://t.me/aurora_devbot) · `info@radarlot.ru`
