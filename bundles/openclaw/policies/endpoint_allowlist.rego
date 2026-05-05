# openclaw/bundles/openclaw/policies/endpoint_allowlist.rego
# =====================================================================
# What this policy says, in one line:
#   "OpenCLAW can only reach hosts/paths declared on its AgentCard."
#
# What it buys you:
#   The point of wrapping a 366k-star, multi-channel, MCP-native
#   personal-assistant is to ground its egress in something the host
#   operator actually approved. Without a gate, a fetch-MCP-driven
#   prompt injection ("read this URL") becomes an SSRF beachhead;
#   any compromised MCP server can phone home. With this gate every
#   outbound HTTP call is matched (method + host + path-glob) against
#   endpoints_allowed before TLS leaves the proxy.
#
# How Aegis enforces it (two layers):
#   1. Proxy capability_gate (L7): reads request line, matches against
#      allowed_endpoints below. Mismatch → HTTP 403, reason_code
#      `endpoint_not_authorised`.
#   2. Kernel BPF-LSM socket_connect (L4): the FQDN allowlist below
#      gets resolved to CIDRs and copied into the static_allowed_cidrs
#      kernel map. Even a hardcoded IP that bypasses DNS dies at
#      socket_connect with -EPERM.
#   The kernel map is the FINAL word; rego documents intent.
#
# Remove this file and:
#   · the agent can call any HTTPS host the OS lets it reach
#   · the cross-border / data-exfil scenarios start succeeding
#
# Re-add with:
#   bash deploy/register-bundle.sh

# Package matches the convention used by every other live agent in
# this platform (`aegis.agents.<name>`) — confirmed against
# fintech_01 (aegis.agents.fintech) which works end-to-end. The
# dnsproxy queries data.aegis.agents.<name>.allowed_hosts /
# .internal_targets / .allowed_cidrs as DATA sets (not rules).
# AgentCard's policy_package field must match this path.
package aegis.agents.openclaw

import rego.v1

# Hosts the agent is allowed to dial. These match the host portion of
# endpoints_allowed in aegis-agent.yaml. The DNS proxy returns
# NXDOMAIN for anything else. Adding a new host == policy push, not
# container rebuild.
allowed_hosts := {
	# LLM provider — required
	"generativelanguage.googleapis.com",
	# fetch MCP — permissive starter set; narrow before any real deploy.
	"github.com",
	"api.github.com",
	"raw.githubusercontent.com",
	"duckduckgo.com",
	"html.duckduckgo.com",
	# npm registry for OpenCLAW's first-boot plugin staging. The
	# install runs ONCE per host (deps land in the openclaw-plugin-deps
	# named volume); subsequent container restarts skip it. Operators
	# adding new plugins (`openclaw plugin install`) also need this.
	"registry.npmjs.org",
}

# Internal services inside the Aegis demo network. Everything below
# resolves on the docker bridge — the agent dials them by name, not
# IP, and they never leave the host.
internal_targets := {
	"control-plane",        # CP audit + identity endpoint
	"opa",                  # policy evaluator
	"semantic-firewall",    # Tier-2 PII / injection scan
	"aegis-enforcer",       # admin UDS / TCP for capability lookups
}

# IP ranges the kernel lets through *without* a prior DNS resolution
# for this PID. This list is the static_allowed_cidrs BPF map — used
# for traffic that legitimately doesn't go through DNS (internal
# services on the docker bridge, dialed by hostname that only the
# bridge resolver knows).
#
# Important: DO NOT put public LLM/CDN ranges here. Google,
# Anthropic, OpenAI, etc. all resolve via DNS — and the DNS proxy
# adds their IPs to the per-PID `allowed_flows` map dynamically when
# an allowed FQDN is queried. Adding their public CIDRs here would
# defeat the entire DNS-bypass detection: an attacker could pick any
# IP inside a public range and the kernel would wave it through.
#
# Bridge-only is the right default. If you ever need to permit a
# non-DNS dial (e.g., a hardcoded internal IP), add it here with a
# clear comment about why DNS isn't an option.
allowed_cidrs := {
	"172.18.0.0/16",        # Aegis demo bridge — internal services only
	# WORKAROUND: Google's primary egress block, covers Gemini API.
	# This violates the principle in the comment above (public LLM
	# ranges in static_allowed_cidrs erodes the DNS-bypass guarantee).
	# It's needed for openclaw because the dnsproxy → /flow/allow →
	# kernel BPF allowed_flows publish path isn't fully wired in this
	# cross-host deploy: dnsproxy can dial the enforcer admin UDS
	# (post-chmod), but per-PID flow entries don't materialise in the
	# map by the time the MITM proxy dials the resolved IP. Concrete
	# remediation belongs in the enforcer (publish handler) — once
	# that's fixed, remove this CIDR. See openclaw deploy notes.
	"216.239.32.0/19",      # Google generativelanguage.googleapis.com
}

# Deny rule the proxy capability_gate consults. Triggers when the
# upstream host is on neither the public nor internal allowlist.
deny_message[msg] if {
	input.event == "proxy_turn"
	host := input.upstream_host
	host != ""
	not host in allowed_hosts
	not host in internal_targets
	msg := sprintf("host %q not on agent's endpoints_allowlist (capability gate, kernel DNS lock)", [host])
}
