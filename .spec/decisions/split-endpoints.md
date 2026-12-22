---
id: ontic.decision.split_endpoints
status: accepted
date: 2026-12-04
affects:
  - ontic.access
  - ontic.tools
  - ontic.runtime.floor
---

# Browser on 127.0.0.1:4848 is the only serve target, on Ontic's own personal-tailnet node; agent and ops routes stay on 4849

## Context

Architecture 03 §14 planned one endpoint on 127.0.0.1:4848, served through homebox's OS tailscaled at :8443 on the Northwind work tailnet. A `LoopbackOnly` plug was to keep `/mcp`, `/gate`, `/healthz` and `/ops` local.

Red team 04a T6 showed that the plug passes everything. tailscale serve proxies from 127.0.0.1, so every request from any device on the work tailnet looks local. `TailnetUser` sat only in the browser pipeline, `/healthz` and `/ops/drain` sat outside any pipeline, and a per-IP login limit would see one address for every client.

04e C1 found the phone problem. homebox's OS tailscaled is on the work tailnet, where the owner's iOS devices were last seen 2026-09-27. Their phone is online on the personal tailnet, where Clay already runs a userspace tailscaled node on homebox. An iPhone holds one active tailnet, so a work-tailnet URL means switching tailnets before every morning check.

05 Q1 offered three options: (a) Ontic's own userspace node on the personal tailnet, (b) a second port on Clay's node, which goes down whenever Clay's node restarts, and (c) the work tailnet. In review (07), the owner was unsure anything special was needed and said they could switch tailnets if not. Option (a) stands, at the cost of one sign-in link at A4, with switching tailnets as their named fallback.

## Decision

- Two Phoenix endpoints. `OnticWeb.Endpoint` on 127.0.0.1:4848 serves the browser: login, LiveViews and `/files`. `OnticWeb.AgentEndpoint` on 127.0.0.1:4849 serves `/mcp`, `/gate`, `/gate/hello`, `/healthz` and `/ops/*`. The browser endpoint answers 404 for those paths.
- 4848 is the only tailnet serve target. Nothing proxies 4849.
- Ontic runs its own userspace tailscaled node on the personal tailnet. Its plist copies Clay's LaunchAgent with its own `--statedir` (~/.local/state/tailscale-ontic), socket and `--port=0`. `bin/ontic-tailnet` loads it, runs `tailscale up` with hostname `ontic`, and runs `tailscale serve --bg` to http://127.0.0.1:4848. The URL is `https://ontic.<personal tailnet>.ts.net`. At the desk the owner uses http://127.0.0.1:4848.
- `OnticWeb.Plugs.TailnetUser`: a request that came through tailscale serve must carry the configured `Tailscale-User-Login`, their personal login, read from ~/.config/ontic/tailnet_login. A request straight to loopback skips that check and still needs the password. A refusal names the missing or wrong header.
- `/mcp` and `/gate` accept only a per-session bearer, hashed in `mcp_tokens` and revoked at session end. `/ops` accepts a bearer from ~/.config/ontic/ops.key, compared in constant time. Pages never accept a bearer, and agent routes never accept the browser cookie.
- No per-IP login rate limit (04c B2).
- `check_origin` lists the tailnet URL and http://127.0.0.1:4848.

## Consequences

- Nobody on the work tailnet can reach Ontic, and nothing on any tailnet can reach the agent or ops routes.
- The phone stays on the personal tailnet. The cost is a second userspace tailscaled on homebox and one node login that the owner opens once.
- Triage is Northwind work, and its pages now travel over their personal tailnet. Only their devices sit on it, and they let option (a) stand knowing that.
- Only A4 waits on the node. A0 to A3b ship to homebox on loopback. A4's gate: a forged `Tailscale-User-Login` through the tailnet URL is refused, and the owner signs in on the phone over cellular without switching tailnets.
- Local agents can still reach 4848 directly, so the password and the 60-day cookie stay required.
- Harness MCP clients and warden's guard reach Ontic on 4849 through `ONTIC_MCP_URL` and `ONTIC_GATE_URL`.
- `ontic-ship`'s smoke adds `GET /login` through the tailnet URL once A4 lands.
- If the node does not work out, the owner switches the phone's tailnet, and A4's gate stays the same.
