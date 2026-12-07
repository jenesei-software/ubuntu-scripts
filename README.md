# Ubuntu Scripts

This repository is a collection of isolated server setup scripts.

Each folder is a separate module. A module keeps its own scripts, its own `env.example`, and its own local `.env` file. Scripts should not depend on another module's `.env` unless that dependency is explicitly documented.

## Requirements

Before you begin, make sure you have:

* a server running **Ubuntu 24.04**
* root access to the server
* a domain name already pointed to the server if you want Caddy to issue TLS certificates
* a valid SSH public key for the `ubuntu/` module
* the ability to open the required ports from the internet

## Root Checkout

Download this repository once as `root` and run every module from that same checkout:

```bash
ssh root@YOUR_SERVER_IP
apt update && apt install -y git
git clone https://github.com/jenesei-software/ubuntu-scripts.git ubuntu-scripts
cd ubuntu-scripts
```

Do not copy module scripts into service users' home directories. Service modules can create their own Linux users internally, but the scripts stay in the root-owned `ubuntu-scripts` directory.

Service user model: [wiki/service-users.md](wiki/service-users.md)

## Structure

```text
.
|-- README.md
|-- caddy/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-caddy.sh
|-- cloudflare-http/
|   |-- env.example
|   |-- apply-rules.sh
|   |-- check-setup.sh
|   `-- setup-cloudflare-http.sh
|-- coolify/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-coolify.sh
|-- coolify-node/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-coolify-node.sh
|-- authentik/
|   |-- env.example
|   |-- check-setup.sh
|   |-- setup-authentik.sh
|   |-- setup-mailcow-oidc.sh
|   `-- setup-youtrack-oidc.sh
|-- ghost/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-ghost.sh
|-- mailcow/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-mailcow.sh
|-- mistgate/
|   |-- env.example
|   |-- check-setup.sh
|   |-- setup-mistgate.sh
|   |-- update-mistgate.sh
|   `-- windows/
|       |-- mistgate-node-setup.cmd
|       `-- mistgate-node-setup.ps1
|-- netdata/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-netdata.sh
|-- remnawave-node/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-remnawave-node.sh
|-- remnawave-panel/
|   |-- env.example
|   |-- check-setup.sh
|   |-- setup-remnawave-panel.sh
|   `-- setup-subscription-page.sh
|-- supabase/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-supabase.sh
|-- uptime-kuma/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-uptime-kuma.sh
|-- youtrack/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-youtrack.sh
|-- umami/
|   |-- env.example
|   |-- check-setup.sh
|   `-- setup-umami.sh
|-- web-audits/
|   |-- env.example
|   |-- check-setup.sh
|   `-- run-web-audit.sh
|-- ubuntu/
|   |-- env.example
|   |-- fix-ssh-password-auth.sh
|   |-- setup-ubuntu.sh
|   `-- check-setup.sh
`-- wiki/
    |-- caddy.md
    |-- cloudflare-http.md
    |-- coolify.md
    |-- coolify-node.md
    |-- authentik.md
    |-- ghost.md
    |-- ghost-coolify.md
    |-- mailcow.md
    |-- mistgate.md
    |-- netdata.md
    |-- remnawave-node.md
    |-- remnawave-panel.md
    |-- service-users.md
    |-- supabase.md
    |-- uptime-kuma.md
    |-- youtrack.md
    |-- umami.md
    |-- web-audits.md
    `-- ubuntu.md
```

## Modules

### `ubuntu/`

Base Ubuntu hardening with key-only SSH authentication. The setup uses an early managed OpenSSH drop-in, and the check validates effective settings with `sshd -T`.

Use only `ubuntu/.env`:

```bash
cd ~/ubuntu-scripts/ubuntu
cp env.example .env
nano .env
bash setup-ubuntu.sh
bash check-setup.sh
```

`MISTGATE_ROLE` tunes the base for Mistgate without installing it:

* `none` (default) — only SSH is open.
* `panel` — opens `80/tcp` and `443/tcp` for the panel.
* `node` — opens `80/tcp` and `443/tcp`, optionally adds the panel SSH key to `USER_NAME`, and optionally grants passwordless sudo so the panel's SSH node installer works.

```bash
cd ~/ubuntu-scripts/ubuntu
cp env.example .env
nano .env                         # MISTGATE_ROLE=panel or node
bash setup-ubuntu.sh
```

The base keeps root and password SSH disabled. For a node, `MISTGATE_PANEL_SSH_NOPASSWD=true` is the explicit trade-off for automatic installation; otherwise use the panel's manual one-time command. Then install the panel from `mistgate/` or add the node in the panel UI.

Documentation: [wiki/ubuntu.md](wiki/ubuntu.md)

### `caddy/`

Caddy installation and optional reverse proxy configuration.

Base install without a domain:

```bash
cd ~/ubuntu-scripts/caddy
bash setup-caddy.sh
bash check-setup.sh
```

If `caddy/.env` is missing, or if `CADDY_DOMAIN` and `CADDY_UPSTREAM` are empty, the script installs and starts Caddy without replacing the current Caddyfile. Service modules can add their own domains later.

Documentation: [wiki/caddy.md](wiki/caddy.md)

### `cloudflare-http/`

Restricts Docker-published HTTP/HTTPS ports to Cloudflare's network, so a service behind Cloudflare
cannot be reached by talking to the origin address directly. That is what makes a CDN-based decision —
geo, consent, access rules — trustworthy: the headers such a decision reads are not checked against
the source, so an open origin lets any client spoof them.

The rules live in the `DOCKER-USER` iptables chain, because Docker publishes ports with its own rules
that are evaluated before UFW. The module owns exactly one chain and one jump rule and never touches
the rest of the chain.

```bash
cd ~/ubuntu-scripts/cloudflare-http
cp env.example .env
nano .env
bash setup-cloudflare-http.sh
bash check-setup.sh
```

Run it on the server that serves the domain, after the domain is proxied through Cloudflare. Verify
from an outside host: the CDN address keeps working, the origin address times out.

Documentation: [wiki/cloudflare-http.md](wiki/cloudflare-http.md)

### `coolify/`

One self-hosted Coolify control plane using the official Coolify installer.

Use a fresh, dedicated Ubuntu 24.04 server. The recommended installation order is `ubuntu/` followed directly by `coolify/`. Do not install the repository's `caddy/` module on the same server: Coolify manages its own proxy and needs public ports `80/443`.

```bash
cd ~/ubuntu-scripts/coolify
cp env.example .env
nano .env
bash setup-coolify.sh
bash check-setup.sh
```

Coolify manages the host it runs on (the `localhost` server) over SSH as `root` with a key. The `ubuntu/` module sets `PermitRootLogin no`, so deploying resources on the Coolify host itself requires allowing root key login first; see [wiki/coolify.md](wiki/coolify.md). Deploying to remote servers is unaffected.

After installation, replace `SERVER_IP` with the server's public IP and open `http://SERVER_IP:8000` in a web browser for the initial login. For example, if SSH uses `root@203.0.113.10`, open `http://203.0.113.10:8000`. Configure `https://coolify.example.com` as the instance domain in Coolify; after HTTPS works, use the domain instead of port `8000`.

Immediately create the first administrator if predefined credentials were not set in `coolify/.env`. With the default `COOLIFY_CONFIGURE_UFW=true`, the setup adds UFW allow rules for `80`, `443`, `8000`, `6001`, and `6002`, but it does not enable UFW or change the hosting provider's firewall.

Documentation: [wiki/coolify.md](wiki/coolify.md)

### `coolify-node/`

Prepares a server so the panel can manage it. Run it on the server that will be managed, not on the
panel: it creates an unprivileged user, authorizes the panel's public key and grants passwordless
sudo. Docker and the proxy are installed by the panel afterwards, through the access this module
gives it.

Create the key in the panel first — **Settings → Keys & Tokens → + Add** — and copy the public half:

```bash
cd ~/ubuntu-scripts/coolify-node
cp env.example .env
nano .env          # COOLIFY_SSH_PUBLIC_KEY=ssh-ed25519 AAAA...
bash setup-coolify-node.sh
bash check-setup.sh
```

Then in the panel: **Servers → + Add** with the address, the SSH port, the configured user and that
key, followed by **Validate**, **Docker → Install Docker** and **Proxy → Start Proxy**.

Documentation: [wiki/coolify-node.md](wiki/coolify-node.md)

### `youtrack/`

One YouTrack Server instance behind the existing system Caddy.

```bash
cd ~/ubuntu-scripts/youtrack
cp env.example .env
nano .env
bash setup-youtrack.sh
bash check-setup.sh
```

On a new installation, finish the JetBrains setup wizard and use the public HTTPS URL as the YouTrack Base URL.

When an external OIDC provider is behind a CDN, the optional `YOUTRACK_OIDC_HOST` and `YOUTRACK_OIDC_ORIGIN_IP` pair pins only the YouTrack container's server-to-server connection to the provider origin while browsers continue through the CDN.

Documentation: [wiki/youtrack.md](wiki/youtrack.md)

### `authentik/`

One Authentik identity provider behind the existing system Caddy, with optional native OIDC integrations for YouTrack 2026.1+ and Mailcow 2025-03+.

```bash
cd ~/ubuntu-scripts/authentik
cp env.example .env
nano .env
chmod 600 .env
bash setup-authentik.sh
bash check-setup.sh
```

Set `AUTHENTIK_ADMIN_USERNAME` and a non-placeholder `AUTHENTIK_ADMIN_PASSWORD` of at least 16 characters before the first run. The setup configures that administrator automatically; normal reruns preserve its password unless `AUTHENTIK_ADMIN_PASSWORD_ROTATE=true` is explicitly enabled for one run.

After both services are initialized, prepare the YouTrack OIDC provider:

```bash
cd ~/ubuntu-scripts/authentik
bash setup-youtrack-oidc.sh
```

YouTrack generates a unique redirect URI for each OpenID Connect module, so the integration uses two passes: create the Authentik provider, copy the redirect URI shown by YouTrack into `authentik/.env`, then rerun `setup-youtrack-oidc.sh`. The complete safe setup sequence is in the module guide.

Documentation: [wiki/authentik.md](wiki/authentik.md)

### `mailcow/`

One pinned Mailcow groupware and mail server on a dedicated VPS. The web UI stays behind the existing system Caddy, while SMTP, IMAP, POP3, and ManageSieve use their standard direct ports. The setup also installs automatic Caddy certificate synchronization for Mailcow's mail protocols.

```bash
cd ~/ubuntu-scripts/mailcow
cp env.example .env
nano .env
chmod 600 .env
sudo bash setup-mailcow.sh
sudo bash check-setup.sh
```

After Mailcow and the separate Authentik VPS are ready, run `authentik/setup-mailcow-oidc.sh` on the Authentik VPS and complete Generic-OIDC in the Mailcow administrator UI. Keep the Mailcow hostname DNS-only in Cloudflare.

Documentation: [wiki/mailcow.md](wiki/mailcow.md)

### `mistgate/`

One self-hosted Mistgate panel for a small VPN fleet, with its own TLS listener and a hidden admin.
The panel owns `80/443` and installs node agents itself, over SSH from the admin UI or with a one-time manual command; there is no separate node module.

```bash
cd ~/ubuntu-scripts/mistgate
cp env.example .env
nano .env
bash setup-mistgate.sh
bash check-setup.sh
```

Point the panel hostname directly at the server: node agents pin the panel CA, and Let's Encrypt validates the domain on the server, so a CDN or TLS-terminating proxy in front of the panel does not work. Use a dedicated server; do not combine it with `caddy/` or Coolify unless you select `MISTGATE_TLS_MODE=caddy`.

Decoy sites for nodes are configured in the panel admin: open a node, then **Server → Decoy site**, and upload a ZIP/TAR archive or choose the built-in page. The panel's own public address keeps the built-in page.

For nodes, set `MISTGATE_ROLE=node` in `ubuntu/.env` so the base opens `80/443`, then add the node in the panel. With the hardened base (root login and password auth closed, custom SSH port), use the manual one-time command from **Nodes → Add node**, or add the panel key plus `MISTGATE_PANEL_SSH_NOPASSWD=true` for the SSH auto-install. The module guide has both paths.

On Windows, `mistgate/windows/mistgate-node-setup.cmd` prepares a fresh node from one window: it asks for the IPv4 address, the current root password and the deploy public key, generates the root/deploy passwords and a new SSH port, runs `ubuntu/setup-ubuntu.sh` with `MISTGATE_ROLE=node`, checks the result, and saves a ready env file in `%USERPROFILE%\Desktop\mistgate-nodes`.

Updates use the same signed-release verification and keep an automatic rollback:

```bash
cd ~/ubuntu-scripts/mistgate
MISTGATE_UPGRADE_CONFIRMED=true bash update-mistgate.sh
```

Documentation: [wiki/mistgate.md](wiki/mistgate.md)

### `ghost/`

One production Ghost instance behind Caddy.

Use only `ghost/.env`:

```bash
cd ~/ubuntu-scripts/ghost
cp env.example .env
nano .env
bash setup-ghost.sh
bash check-setup.sh
```

The Ghost module is started by root from this checkout and creates/uses the Ghost system user from `ghost/.env` only for running Ghost itself.

Do not run it on a Coolify node: system Caddy and Coolify's proxy both need `80/443`. On a Coolify-managed server, deploy Ghost as a Docker Compose service instead; the migration and domain procedure is documented in [wiki/ghost-coolify.md](wiki/ghost-coolify.md).

Documentation: [wiki/ghost.md](wiki/ghost.md)

### `uptime-kuma/`

One Uptime Kuma status monitor behind Caddy.

Use only `uptime-kuma/.env`:

```bash
cd ~/ubuntu-scripts/uptime-kuma
cp env.example .env
nano .env
bash setup-uptime-kuma.sh
bash check-setup.sh
```

Default public URL: `https://status.cyrilstrone.com`

Documentation: [wiki/uptime-kuma.md](wiki/uptime-kuma.md)

### `netdata/`

One Netdata server dashboard behind Caddy basic auth.

Use only `netdata/.env`:

```bash
cd ~/ubuntu-scripts/netdata
cp env.example .env
nano .env
bash setup-netdata.sh
bash check-setup.sh
```

Default public URL: `https://server.cyrilstrone.com`

Documentation: [wiki/netdata.md](wiki/netdata.md)

### `remnawave-panel/`

One Remnawave Panel instance and bundled subscription page behind Caddy.

Use only `remnawave-panel/.env`:

```bash
cd ~/ubuntu-scripts/remnawave-panel
cp env.example .env
nano .env
bash setup-remnawave-panel.sh
```

After creating the first Remnawave admin and API token, run:

```bash
cd ~/ubuntu-scripts/remnawave-panel
bash setup-subscription-page.sh
bash check-setup.sh
```

Documentation: [wiki/remnawave-panel.md](wiki/remnawave-panel.md)

### `remnawave-node/`

One Remnawave Node with Docker and direct node ports.

Use only `remnawave-node/.env`:

```bash
cd ~/ubuntu-scripts/remnawave-node
cp env.example .env
nano .env
bash setup-remnawave-node.sh
bash check-setup.sh
```

Remnawave Node is not Caddy-managed. It uses `network_mode: host` and listens directly on `PORT_NODE`.

Documentation: [wiki/remnawave-node.md](wiki/remnawave-node.md)

### `supabase/`

One self-hosted Supabase project behind Caddy.

Use only `supabase/.env`:

```bash
cd ~/ubuntu-scripts/supabase
cp env.example .env
nano .env
bash setup-supabase.sh
bash check-setup.sh
```

Supabase requires more resources than the smaller service modules. Use at least 4 GB RAM, with 8 GB+ RAM recommended.

Documentation: [wiki/supabase.md](wiki/supabase.md)

### `umami/`

One Umami Analytics instance behind Caddy.

Use only `umami/.env`:

```bash
cd ~/ubuntu-scripts/umami
cp env.example .env
nano .env
bash setup-umami.sh
bash check-setup.sh
```

Documentation: [wiki/umami.md](wiki/umami.md)

### `web-audits/`

One-off website audits with Lighthouse CI and sitespeed.io.

Use only `web-audits/.env`; the env file is optional:

```bash
cd ~/ubuntu-scripts/web-audits
cp env.example .env
nano .env
bash run-web-audit.sh
```

Reports are saved under `web-audits/reports/<site>/<timestamp>/` and can be zipped for download to Windows.

Documentation: [wiki/web-audits.md](wiki/web-audits.md)

## Firewall Summary

The Ubuntu module opens:

* `PORT_SSH/tcp`

The Caddy module opens:

* `80/tcp`
* `443/tcp`

The Cloudflare HTTP module opens nothing. It restricts the ports other modules publish: after it runs,
Docker-published `80/tcp` and `443/tcp` accept connections from Cloudflare's ranges only, and every
other source is dropped. It filters those ports directly in the `DOCKER-USER` chain, because Docker
publishes them with rules that ordinary UFW rules do not apply to.

The Coolify module opens:

* `80/tcp`
* `443/tcp`
* `8000/tcp`
* `6001/tcp`
* `6002/tcp`

Coolify publishes ports through Docker. Docker NAT rules can bypass ordinary UFW filtering, so use the provider firewall to control public exposure. After configuring a Coolify domain and integrated proxy, direct access to `8000`, `6001`, and `6002` can normally be closed at the provider firewall.

The Mistgate panel module opens `80/tcp` and `443/tcp` for the panel itself (and `8443/tcp` only in `MISTGATE_TLS_MODE=caddy`, for the node agent listener). It does not use Docker, so ordinary UFW rules apply. UFW is never enabled by the module; it only adds rules when UFW is already active. Node servers are installed by the panel, not by a repository module: the panel's installer opens `80/tcp`, `443/tcp`, and `443/udp` in an active UFW, and the agent adds the UDP/TCP ports of the profiles it applies.

The Ghost module does not open public ports directly. Ghost listens on a local port, and Caddy proxies public HTTP/HTTPS traffic to it.

The Umami module does not open public ports directly. Umami listens on a local port, and Caddy proxies public HTTP/HTTPS traffic to it.

The Uptime Kuma module does not open public ports directly. Uptime Kuma listens on a local port, and Caddy proxies public HTTP/HTTPS traffic to it.

The YouTrack and Authentik modules do not open public application ports directly. Their HTTP ports bind to loopback, and the existing system Caddy terminates public HTTPS. Authentik's internal HTTPS port also remains loopback-only.

The Mailcow web ports bind to loopback and Caddy owns public `80/tcp` and `443/tcp`. Mailcow publishes `25/tcp`, `465/tcp`, `587/tcp`, `143/tcp`, `993/tcp`, `110/tcp`, `995/tcp`, and `4190/tcp` directly through Docker. Docker forwarding can bypass ordinary UFW `INPUT` rules; manage exposure with the provider firewall or `DOCKER-USER` rules. The Mailcow hostname must be DNS-only in Cloudflare.

The Netdata module does not open public ports directly. Netdata listens on a local port, and Caddy proxies public HTTP/HTTPS traffic to it. Netdata is protected with Caddy basic auth by default.

The Supabase module does not open public ports directly. Supabase Kong and Supavisor are bound to local IP addresses by default, and Caddy proxies public HTTP/HTTPS traffic to Kong.

The Remnawave Panel module does not open public ports directly. Remnawave Panel and the bundled subscription page are bound to local IP addresses by default, and Caddy proxies public HTTP/HTTPS traffic to them.

The Remnawave Node module restricts `PORT_NODE/tcp` to `PANEL_IP`, opens each TCP/UDP rule from `PORT_ARRAY_INBOUNDS` (`port/tcp`, `port/udp`, or `port/both`), and opens `80/tcp` plus `443/tcp` when `SERVER_DOMAIN` is set for certificate issuance. Caddy is not used by this module.

The Caddy module installs UFW if needed and adds the HTTP/HTTPS rules. It does not force-enable UFW by itself, because enabling a firewall from an isolated Caddy script could affect SSH access on servers that did not run the Ubuntu module first.

## Rules For New Modules

* Follow the production and verification requirements in [AGENTS.md](AGENTS.md).
* Put each install target in its own folder.
* Put module-specific variables in that folder's `env.example`.
* Make scripts default to that folder's `.env`.
* Keep module docs in `wiki/<module>.md`.
* Do not add module-level README files unless there is a specific reason.
* Avoid reading root `.env` files.
