# OpenCLAW × Aegis Mesh — sidecar split

Two containers, one network namespace.

```
   openclaw-proxy (netns owner)        openclaw (bot, joins netns)
   ─────────────────────────           ──────────────────────────
   - aegis-proxy :15041 :15040         - node /app/openclaw.mjs
   - dnsproxy 127.0.0.1:5353           - undici-shim (fetch shim)
   - iptables :443/:53 REDIRECT        - cap_drop ALL, no NET_ADMIN
   - NET_ADMIN cap                     - HTTPS_PROXY=127.0.0.1:15041
   - docker.sock RO (bot discovery)    - label com.aegis.bot=openclaw
   - publishes :18789 (bot listener)
```

Why split: the wrap-mode shared cgroup let bot traffic look identical to proxy traffic at the kernel BPF layer. Separate containers → separate cgroups → kernel can distinguish + attribute.

Build: `./scripts/build-and-push-openclaw.sh` (builds both images).
Tags: `OPENCLAW_BOT_TAG`, `OPENCLAW_PROXY_TAG` in `.env`.
