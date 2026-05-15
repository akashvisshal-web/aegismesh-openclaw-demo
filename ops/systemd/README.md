# OpenCLAW × AegisMesh — systemd mode

Bare-host (no Docker) deployment of the openclaw bot under AegisMesh. The
default and recommended deploy uses Docker (`docker-compose.aegis.yml`);
this directory is for operators who cannot or will not run Docker on their
nodes — bare-metal Linux, embedded targets, security-hardened distros that
block container runtimes, regulated environments that require systemd-level
auditing.

## Topology

Three systemd units run on the node:

| Unit                       | What it does                                          |
|----------------------------|-------------------------------------------------------|
| `spire-agent.service`      | Workload-attests to the core node's spire-server      |
| `aegis-proxy.service`      | Per-node L7 capability gate + DNS proxy + MITM CA     |
| `openclaw-bot.service`     | OpenCLAW gateway wrapped by `aegis run`               |

Each bot tenant gets its own `<tenant>-bot.service` unit, copied from
`openclaw-bot.service` and re-tuned. One `aegis-proxy.service` serves all
bots on the node — the proxy enumerates them via the registry-file
DiscoveryProvider (`/var/run/aegis/agents/*.json`).

## Pre-requisites

The operator must provision the node with:

1. **`aegis` CLI + `aegis-proxy` binaries** — download from the
   `aegis-releases` S3 bucket (see `aegis-mesh` repo for instructions).

   ```bash
   sudo install -m 0755 aegis        /usr/local/bin/aegis
   sudo install -m 0755 aegis-proxy  /usr/local/bin/aegis-proxy
   ```

2. **`spire-agent` binary + config** — see SPIRE upstream docs. The unit
   file is shipped with the aegis CLI installer.

3. **`/etc/aegis/node.env`** — operator-written env file with:

   ```bash
   AEGIS_CORE_HOST=<core-node-ip>
   AEGIS_SPIRE_SERVER_ADDR=<core-node-ip>:8081
   AEGIS_TRUST_DOMAIN=aegis.local
   AEGIS_TENANT_ID=openclaw_demo
   AEGIS_BOT_CONTAINER=openclaw     # informational only in systemd mode
   AEGIS_BOT_LISTENER_PORT=18789
   ```

   `chmod 0600` — this file may carry secrets.

4. **Node 24+** (`/usr/bin/node`), git, jq, curl.

5. **openclaw upstream**, extracted to `/opt/openclaw/`:

   ```bash
   sudo mkdir -p /opt/openclaw
   # Option A: extract from the bot image
   docker create --name tmp openclaw/openclaw-bot:0.2.1
   docker cp tmp:/app/. /opt/openclaw/
   docker rm tmp
   # Option B: install from ghcr.io artifacts (operator-defined)
   ```

6. **`/opt/aegis-shim/undici-shim.js`** — copy from `aegis/undici-shim.js`
   in this repo, plus its `undici@7.0.0` npm dep:

   ```bash
   sudo mkdir -p /opt/aegis-shim
   sudo cp aegis/undici-shim.js /opt/aegis-shim/
   (cd /opt/aegis-shim && sudo npm init -y >/dev/null && \
     sudo npm install undici@7.0.0 --no-audit --no-fund)
   ```

7. **Bundle** — copy `bundles/openclaw/` to `/etc/aegis/bundle/`:

   ```bash
   sudo mkdir -p /etc/aegis/bundle
   sudo cp -r bundles/openclaw/. /etc/aegis/bundle/
   ```

8. **System user `openclaw`**:

   ```bash
   sudo useradd --system --create-home --home-dir /var/lib/openclaw \
     --shell /usr/sbin/nologin openclaw
   sudo mkdir -p /var/lib/openclaw/workspace /var/log/openclaw /var/run/aegis
   sudo chown -R openclaw:openclaw /var/lib/openclaw /var/log/openclaw
   ```

9. **`/etc/openclaw/openclaw.env`** with the GEMINI_API_KEY:

   ```bash
   sudo mkdir -p /etc/openclaw
   echo "GEMINI_API_KEY=<your-key>" | sudo tee /etc/openclaw/openclaw.env
   sudo chmod 0600 /etc/openclaw/openclaw.env
   ```

10. **Bundle apply** — push the AgentCard + rego to the control-plane
    (one-shot, same as the docker-mode bundle-applier):

    ```bash
    aegis bundle apply \
      --control-plane http://${AEGIS_CORE_HOST}:18080 \
      /etc/aegis/bundle/
    ```

## Install + start

```bash
sudo cp ops/systemd/aegis-proxy.service   /etc/systemd/system/
sudo cp ops/systemd/openclaw-bot.service  /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now spire-agent aegis-proxy openclaw-bot
```

## Verify

```bash
# All three units green
systemctl status spire-agent aegis-proxy openclaw-bot

# Registry file appears once the bot enrolls
ls /var/run/aegis/agents/
# expected: openclaw.json

# Proxy is reachable on the loopback IP
curl -fsS http://127.0.0.10:15041/healthz

# Bot's webchat listener
curl -fsS http://127.0.0.1:18789/healthz

# Ledger shows the bot enrolled (check the core node)
aegis ledger tail --tenant openclaw_demo
```

## Stop + clean

```bash
sudo systemctl disable --now openclaw-bot aegis-proxy spire-agent
sudo rm -f /etc/systemd/system/{aegis-proxy,openclaw-bot}.service
sudo systemctl daemon-reload
```

State on disk (`/var/lib/openclaw`, `/var/run/aegis`) survives unit
removal — clean those explicitly if doing a full uninstall.

## Notes vs Docker mode

| Aspect                  | Docker mode                              | Systemd mode                                         |
|-------------------------|------------------------------------------|------------------------------------------------------|
| Proxy lifecycle         | `docker compose up` / `service:` cascade | `systemctl restart aegis-proxy`                      |
| Bot discovery           | docker.sock label `com.aegis.bot`        | `/var/run/aegis/agents/*.json` written by `aegis run` |
| Cold-start enrollment   | Compose cascade + netns-watcher          | `aegis run` pre-creates cgroup                       |
| Bot netns               | Shared with proxy (`network_mode: service:`) | Host netns (proxy uses iptables REDIRECT)            |
| Cert distribution       | Named volume `aegis-mitm-ca`             | `/etc/aegis/aegis-mitm.crt` (proxy writes)           |
| Audit/Ledger            | Identical — both report to CP via mTLS   | Identical                                            |

The platform contract (rego policies, AgentCard, bundle layout) is unchanged
between modes — only the launch + discovery surface differs.
