# OpenCLAW × Aegis Mesh

Reference tenant: [OpenCLAW](https://github.com/openclaw/openclaw), a multi-channel AI assistant,
deployed as an AegisMesh agent. Every LLM call, MCP tool dispatch, HTTP egress, and shell exec
the bot attempts is gated by AegisMesh's kernel + proxy layers.

This repository is what an AegisMesh **tenant** owns: a bot image, a bundle (AgentCard + rego),
a compose file, and a small language-specific shim. It does not build, ship, or operate any
AegisMesh component — those live in the [aegis-mesh](https://github.com/akashvisshal-web/aegis-mesh)
repo. AegisMesh runs once per node; openclaw joins as another agent.

The platform-vs-tenant contract is documented in
[`aegis-mesh/docs/TENANT-CONTRACT.md`](https://github.com/akashvisshal-web/aegis-mesh/blob/main/docs/TENANT-CONTRACT.md).

## Deployment modes

OpenCLAW × AegisMesh ships **two** equivalent deployment surfaces. Both yield the same kernel +
proxy enforcement guarantees; they differ only in *how* the bot is launched and *how* the platform
proxy discovers it.

| Mode    | Bot launch                 | Discovery                                     | When to use                                       |
|---------|----------------------------|-----------------------------------------------|---------------------------------------------------|
| Docker  | `docker compose up`        | docker.sock label `com.aegis.bot=openclaw`    | Default — laptops, EC2, anywhere with Docker      |
| Systemd | `systemctl start openclaw-bot` | `/var/run/aegis/agents/openclaw.json` written by `aegis run` | Bare-metal Linux, container-free policy, hardened distros |

Both modes wrap the bot via `aegis run`, which pre-creates the cgroup and (in systemd mode) writes
the registry entry that the platform's `aegis-proxy` reads via its registry-file
DiscoveryProvider. See [`ops/systemd/README.md`](ops/systemd/README.md) for systemd-mode setup.

## Docker mode (default)

Prerequisite: a node already has AegisMesh up via `aegis platform up --profile node` (see
[aegis-cloud](https://github.com/akashvisshal-web/aegis-mesh/tree/main/scripts) for fresh
EC2 bootstrap).

```bash
cp .env.example .env
$EDITOR .env                     # set GEMINI_API_KEY

# 1. Validate the compose against the platform contract.
aegis tenant lint docker-compose.aegis.yml

# 2. Push the bundle (AgentCard + rego) to the control-plane.
aegis bundle apply --tenant openclaw bundles/openclaw/aegis-agent.yaml

# 3. Bring up the bot. The platform's per-node aegis-proxy must already
#    be healthy; the bot joins its netns via network_mode: service:aegis-proxy.
#    The compose must run in the same project as the platform (default name `aegis`):
COMPOSE_PROJECT_NAME=aegis docker compose \
  -f $(aegis platform compose-file) \
  -f docker-compose.aegis.yml \
  up -d openclaw-bundle-applier openclaw

# Quick local smoke
./scripts/smoke-docker.sh
```

WebChat lands on `http://${NODE_HOST}:18789` (the platform proxy publishes the bot's listener).

## Systemd mode (bare-host)

For operators who cannot run Docker on their nodes. See
[`ops/systemd/README.md`](ops/systemd/README.md) for full step-by-step setup. The summary:

```bash
# Pre-flight (one-time per node)
sudo ./scripts/smoke-systemd.sh setup     # prints the manual steps
sudo cp ops/systemd/aegis-proxy.service   /etc/systemd/system/
sudo cp ops/systemd/openclaw-bot.service  /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now spire-agent aegis-proxy openclaw-bot

# Verify
./scripts/smoke-systemd.sh verify
```

## What's gated

The bundle at `bundles/openclaw/` declares the agent's allowed surface. Anything outside it
is denied at the kernel or capability gate, with a hash-chained ledger row.

| Surface | Allowed | Enforced by |
|---|---|---|
| **Tools** | `bash`, `web_search`, `read_file`, `write_file`, `list_directory`, `directory_tree`, `search_files`, `fetch`, `get_current_time`, `convert_time` | Capability gate (proxy L7) |
| **HTTP egress** | `generativelanguage.googleapis.com` (Gemini), `github.com` / `raw.githubusercontent.com` / `duckduckgo.com` (fetch MCP) | Capability gate + kernel `socket_connect` LSM |
| **Exec** | `bash`, `sh`, `node`, `npx`, `git`, `curl`, `grep`/`sed`/`awk`/`cat`/`ls`/`jq`, `python3` | Kernel `bprm_check` LSM (denylist of nmap, nc, ssh, scp, wget, gdb, strace, sudo, …) |
| **Prompt content** | Tier-1 patterns: prompt injection, approval bypass, base64-encoded shell, embedded credentials | Proxy REQUEST hook |

`bundles/openclaw/policies/*.rego` is the source of truth.

## Layout

```
openclaw/
├── aegis/
│   └── undici-shim.js               Node fetch ProxyAgent shim (HTTPS_PROXY honour)
├── bundles/openclaw/
│   ├── aegis-agent.yaml             AgentCard (tools, endpoints, exec, DNS)
│   ├── bootstrap.yaml               M37 declarative first-run state
│   └── policies/*.rego              tool / endpoint / exec / firewall gates
├── config/
│   ├── openclaw.json                OpenCLAW runtime config
│   └── AGENTS.md                    Aegis-aware system prompt (baked into image)
├── docker-compose.aegis.yml         compose overlay — joins platform aegis-proxy netns
├── Dockerfile.openclaw-bot          bot image (Node 24 + openclaw + shim + MITM CA wiring)
└── .env.example                     GEMINI_API_KEY, optional overrides
```

## Build

```bash
# build + push the bot image (operator's CI does this; below shows the local form)
TAG=0.2.0
docker buildx build \
  --platform linux/arm64 \
  --build-arg OPENCLAW_UPSTREAM_IMAGE=ghcr.io/openclaw/openclaw:latest \
  -t 760944857843.dkr.ecr.ap-south-1.amazonaws.com/openclaw/openclaw-bot:${TAG} \
  -f Dockerfile.openclaw-bot \
  --push .
```

`config/openclaw.json` and `config/AGENTS.md` are copied into the image and jq-spliced at
build time into `/etc/openclaw/seed.json`. Config changes are app changes — rebuild + push
to roll them out.

## License

MIT. OpenCLAW is MIT (upstream); AegisMesh policies are MIT-equivalent.
