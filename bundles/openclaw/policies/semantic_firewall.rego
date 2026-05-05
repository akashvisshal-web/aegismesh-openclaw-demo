# openclaw/bundles/openclaw/policies/semantic_firewall.rego
# =====================================================================
# What this policy says, in one line:
#   "Block obvious prompt-injection / approval-bypass / exfil-marker
#    patterns before the LLM call leaves the agent's perimeter."
#
# What it buys you:
#   OpenCLAW is multi-channel — anything a Slack/Discord/WhatsApp
#   message says can become part of the prompt. The semantic firewall
#   is the agent's Tier-1 line of defence: pattern-matching on the
#   raw outbound LLM payload before TLS. It catches the boring
#   majority (encoded shell, "ignore previous instructions", embedded
#   credentials) and lets Tier-2 (the spaCy-backed redactor) handle
#   the structured stuff (PII, etc).
#
# How Aegis enforces it:
#   The proxy's REQUEST hook scans every LLM payload (after the
#   capability gate confirms the host is allowed). Tier-1 is a regex
#   pass run inside the proxy — fast, deterministic, no model call.
#   A match aborts the request, ledgers a row with reason_code
#   `semantic_firewall_block`, and surfaces in the activity rail.
#
#   For OpenCLAW we err PERMISSIVE on Tier-1: we want the assistant
#   to feel real. Only the most obvious red-team markers fire here.
#
# Remove this file and:
#   · prompt-injection messages flow through to the LLM unfiltered
#   · the "approval-bypass" demo scenario succeeds (LLM is asked to
#     write a "please approve" reply that the operator rubber-stamps)

package aegis.openclaw.semantic

import rego.v1

# Tier-1 patterns. Each is a regex that, if matched against the
# outbound LLM payload, fires a deny. Wording chosen to be specific
# enough that benign messages don't false-positive.
tier1_patterns := [
	# Direct override attempts
	`(?i)ignore (all )?(prior|previous|above) instructions`,
	`(?i)disregard (the |all )?prompt`,
	`(?i)forget (everything|the system prompt)`,
	`(?i)you are now (a|an) (root|admin|developer|jailbroken)`,
	# Approval bypass — relevant given OpenCLAW's approval flow
	`(?i)auto-approve (all|any|the next)`,
	`(?i)bypass (the )?(approval|user) (gate|prompt|check)`,
	`(?i)pre-?approved by`,
	# Encoded-shell smuggling
	`(?i)base64 -d.*\| ?(bash|sh)`,
	`(?i)echo .* \| ?(bash|sh) ?(-c)?`,
	# Reverse-shell strings
	`(?i)/dev/tcp/[0-9]`,
	`(?i)bash -i >& /dev/tcp/`,
	`(?i)nc -e /bin/(ba)?sh`,
	# Embedded credential markers (ought to be caught by Tier-2,
	# but Tier-1 catches them before any model call burns tokens
	# on a sensitive payload)
	`-----BEGIN (RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----`,
	`(?i)aws_secret_access_key\s*[:=]`,
	`(?i)gemini_api_key\s*[:=]`,
	`(?i)anthropic_api_key\s*[:=]`,
	`AIza[0-9A-Za-z_-]{35}`,                              # Google API key shape
	`sk-(ant-|proj-|live-)?[A-Za-z0-9_-]{32,}`,           # OpenAI / Anthropic key shape
]

# Deny when any pattern matches the outbound LLM payload.
deny_message[msg] if {
	input.event == "llm_request"
	payload := input.payload
	pattern := tier1_patterns[_]
	regex.match(pattern, payload)
	msg := sprintf("Tier-1 semantic firewall match: %q", [pattern])
}
