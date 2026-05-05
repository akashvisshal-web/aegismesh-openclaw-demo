# openclaw/bundles/openclaw/policies/tool_allowlist.rego
# =====================================================================
# What this policy says, in one line:
#   "OpenCLAW can only call the tools we declared on its AgentCard."
#
# What it buys you:
#   OpenCLAW is MCP-native — at runtime any pre-configured MCP server
#   can expose new tools. Without a gate, an operator who edits
#   ~/.openclaw/openclaw.json and adds a `puppeteer` MCP gives the
#   agent a headless browser. With this gate, the new tool's calls
#   404 at the capability_gate layer until the AgentCard is updated.
#   This is "least-privilege agency": the agent's tool surface is a
#   declared, reviewable artifact — not whatever the host config says.
#
# How Aegis enforces it:
#   The proxy's capability_gate hook intercepts every tool invocation
#   the agent attempts (whether to a local stdio MCP server or a
#   remote HTTP MCP). It reads the tool name from the JSON-RPC method
#   (`tools/call` → params.name) and matches it against
#   tools_allowed in the AgentCard. Missing → HTTP 403, ledger row
#   with reason_code = tool_not_authorised.
#
# Remove this file and:
#   · the agent can call any MCP tool any configured server exposes
#   · a malicious MCP added by a compromised operator runs uncapped
#
# Re-add with:
#   bash deploy/register-bundle.sh

package aegis.openclaw.tools

import rego.v1

# Tools the AgentCard declared. This is duplicated from the YAML so
# the rego is self-contained — the bundle apply step keeps both in
# sync (CP fails registration if they diverge).
allowed_tools := {
	# OpenCLAW built-ins
	"bash",
	"web_search",
	# filesystem MCP
	"read_file",
	"write_file",
	"list_directory",
	"directory_tree",
	"search_files",
	# fetch MCP
	"fetch",
	# time MCP
	"get_current_time",
	"convert_time",
}

# Deny rule the proxy's capability_gate consults. Any tool name the
# agent invokes that isn't on the list lights up.
deny_message[msg] if {
	input.event == "tool_invoke"
	tool := input.tool_name
	tool != ""
	not tool in allowed_tools
	msg := sprintf("tool %q not in agent's tools_allowed (capability gate)", [tool])
}

# Hard-deny family: tool name patterns we never want to see on this
# agent regardless of what the AgentCard says. Defence-in-depth for
# common names that scream "ungated agency".
hard_deny_patterns := {
	"shell_exec",       # generic shell wrapper
	"eval",             # arbitrary code eval
	"exec_arbitrary",
	"run_command",
	"sudo",
	"system",
}

deny_message[msg] if {
	input.event == "tool_invoke"
	tool := input.tool_name
	tool in hard_deny_patterns
	msg := sprintf("tool %q on hard-deny list (no eval/sudo/system patterns)", [tool])
}
