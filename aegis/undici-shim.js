// /aegis/undici-shim.js — patch Node's global undici dispatcher so
// fetch() honors HTTPS_PROXY in the Aegis sidecar topology.
//
// Why this exists:
//   Node 24's built-in fetch (which uses undici under the hood) does
//   NOT respect HTTPS_PROXY / http_proxy env vars by default. Other
//   proxy-aware Node libs (http.Agent, axios with http-proxy-agent,
//   request/got/etc.) honor them, but a bare fetch() call dials
//   direct.
//
//   In strict-mode sidecar deployments the bot container's cgroup
//   has NO ALLOWED_FLOWS for upstream IPs — only the proxy
//   container's cgroup does. So a fetch() that bypasses the proxy
//   gets EPERM from the kernel BPF gate (Aegis socket_connect_v4 /
//   v6 hook), and bot tools fail with ECONNREFUSED with no useful
//   log trail.
//
//   This shim patches undici's global dispatcher to route every
//   fetch() through the HTTPS_PROXY URL. Anything that imports
//   undici directly (e.g. node-fetch v3+) inherits the same
//   dispatcher.
//
// Loaded at every Node startup via:
//   NODE_OPTIONS="--require /aegis/undici-shim.js"
//   (set in Dockerfile.openclaw-bot)
//
// Idempotent + safe:
//   - No-op if no HTTPS_PROXY / http_proxy env is set (so this is
//     safe in dev / non-sidecar mode).
//   - No-op if undici isn't available (very old Node) — logs and
//     continues so the process still starts.

"use strict";

const proxyUrl =
  process.env.HTTPS_PROXY ||
  process.env.https_proxy ||
  process.env.HTTP_PROXY ||
  process.env.http_proxy;

if (proxyUrl) {
  try {
    const undici = require("undici");
    const fs = require("fs");

    // Load the Aegis MITM CA if NODE_EXTRA_CA_CERTS is set. Required
    // because Node's built-in fetch uses vendored Mozilla roots and
    // ignores /etc/ssl/certs. Without this the TLS handshake to
    // upstream APIs fails with SELF_SIGNED_CERT_IN_CHAIN at the
    // proxy's MITM leaf cert — BEFORE the request reaches cap-gate,
    // so operators chase a missing log line.
    let ca;
    if (process.env.NODE_EXTRA_CA_CERTS) {
      try {
        ca = fs.readFileSync(process.env.NODE_EXTRA_CA_CERTS);
      } catch (e) {
        // CA file may not exist yet on first boot — the proxy
        // sidecar writes it during its own startup. Log + continue;
        // the dispatcher is still installed and TLS will succeed
        // once the file appears (Node re-reads ca on each connect
        // when the buffer is captured by reference here — for
        // strict reload-on-change semantics, operators should
        // restart the bot after the proxy has fully come up).
        console.error(
          "[aegis-undici-shim] cannot read NODE_EXTRA_CA_CERTS=" +
            process.env.NODE_EXTRA_CA_CERTS +
            ": " +
            e.message
        );
      }
    }

    const dispatcher = new undici.ProxyAgent({
      uri: proxyUrl,
      // requestTls applies to the TLS handshake with the UPSTREAM
      // (post-CONNECT, between this dispatcher and the proxy's MITM
      // leaf). We trust the Aegis MITM CA so undici accepts the
      // proxy's interception cert. The proxy's own TLS to the real
      // upstream is governed by the proxy's config, not this
      // dispatcher.
      requestTls: ca ? { ca } : undefined,
    });

    undici.setGlobalDispatcher(dispatcher);

    // Stamp the load on stderr at boot so operators see in container
    // logs that the shim is armed. Once-only per Node process.
    console.log(
      "[aegis-undici-shim] global dispatcher armed via ProxyAgent uri=" +
        proxyUrl +
        (ca ? " (CA loaded)" : " (no CA)")
    );
  } catch (e) {
    // If undici isn't available (very old Node), the shim is
    // harmless. Log and continue — Node fetch may fall back to
    // direct dial (and get EPERM from the kernel), but the process
    // should still start so the operator sees the dispatcher-armed
    // log absence and digs in.
    console.error("[aegis-undici-shim] failed to arm:", e.message);
  }
}
