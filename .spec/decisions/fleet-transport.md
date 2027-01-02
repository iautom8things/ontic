---
id: ontic.decision.fleet_transport
status: accepted
date: 2026-12-09
affects:
  - ontic.access
  - ontic.platform
  - ontic.web.shell
---

# Peers read each other's agent endpoint through a dedicated, permitopen-pinned SSH tunnel to a Unix socket; the agent endpoint still listens on loopback only

## Context

FC1 lists the owner's other machines (peers.json) on /instances, all Offline. FC2a has to reach them live: annex, a work host, and homebox, and later a work desktop.

`ontic.decision.split_endpoints` keeps `OnticWeb.AgentEndpoint` on 127.0.0.1:<AGENT_PORT> and says nothing proxies it. A peer needs to read that endpoint from another machine, so the decision needs an amendment, not an exception.

The options the fleet-control plan weighed on 2026-12-08:

- A LAN or tailnet listener on the agent port. annex runs FortiClient and Netskope, which intercept and sometimes drop LAN traffic, and any listener off loopback undoes the reason 4849 exists.
- `ssh <peer> curl ...` or `hc exec` per call. Each call costs 69 to 338 ms of handshake, and neither can hold a stream open, so Ontic would poll.
- One persistent `ssh -N -L` per peer to a local Unix socket. The handshake happens once, a request costs the round trip (16 ms homebox to annex), and an event stream stays open.

Stage 0, verified live on 2026-12-09 from homebox to annex: an authorized_keys line of `restrict,port-forwarding,permitopen="127.0.0.1:<port>"` alone still lets the key run a remote command. Adding `command="/usr/bin/false"` makes command and shell execution fail, while `ssh -N -L` forwarding to the permitted port keeps working.

## Decision

- This amends `ontic.decision.split_endpoints`. `OnticWeb.AgentEndpoint` stays bound to 127.0.0.1:<AGENT_PORT> and no tailnet or LAN listener proxies it. Another of the owner's machines reaches it only through a dedicated SSH tunnel to a Unix socket, and only at `/peer/v1/*`. The browser endpoint answers 404 for `/peer` and every path under it, as it does for `/mcp`, `/gate`, `/healthz` and `/ops`.
- `Ontic.Fleet.Transport` is the behaviour; `Ontic.Fleet.Transport.SshTunnel` is its one real implementation. It runs `ssh -N -T -L <socket>:127.0.0.1:<remote_port> <ssh_target>` under erlexec with `[:kill_group, {:group, 0}, :stderr, :monitor]`, so closing the tunnel or the VM going down ends ssh and its children.
- The SSH key is mandatory and dedicated: peers.json's `ssh_key_path`, sent with `-o IdentitiesOnly=yes -o IdentityAgent=none` and `BatchMode=yes`, so ssh offers that key and nothing from an agent or a prompt. On the peer its authorized_keys line reads `restrict,port-forwarding,permitopen="127.0.0.1:<port>",permitlisten="127.0.0.1:1",command="/usr/bin/false" <key>`. `port-forwarding` allows forwards both ways, and `permitopen` limits one of them. `permitlisten` names a port that only root can listen on, so the key opens no listener there. `command="/usr/bin/false"` is required: without it the key runs commands (Stage 0).
- The socket is `/tmp/ontic-<uid>/p-<hash>-<gen>.sock`, under the 104-byte Unix socket path limit whatever HOME is. The folder is mode 0700 and must belong to the user; ssh binds the socket with mask 0177. Each reconnect takes a new generation, so a late close of an old tunnel never removes the new socket. `Ontic.Tools.Thread.secret?/1` refuses `/tmp/ontic-` paths, and adf's warden guards the same prefix.
- Requests use two Finch pools: `Ontic.Fleet.Finch` for calls (2 s to connect, 3 s to answer and 10 s for the snapshot, no retry, so a POST in FC3 never runs twice) and `Ontic.Fleet.StreamFinch` for the event stream (45 s between chunks, three of the server's 15 s heartbeats). CI runs a stub transport whose requests go to `Req.Test`; no test opens a socket or runs ssh, except one `:host` test of the teardown.
- ssh's stderr sorts a failure into `:auth_error` (a refused key, a host key change, a refused forward: the owner must fix a key) or `:offline` (anything a retry can fix).
- `/peer/v1` needs a bearer from `peers/<peer>.key` in the config directory, compared in constant time (`Plug.Crypto.secure_compare/2`), with the caller's name in `x-ontic-peer`. Both machines keep the same key under each other's name. `peers/<peer>.agent_work.key` and `peers/<peer>.agent_personal.key` hold agent keys for FC3d; every FC2a route takes the operator key only, so an agent key gets 403.
- One side may be out of reach. Its entry then says `"enabled": false` and `"they_connect": true`, and no tunnel is started to it. An agent's question to it goes out on the event stream it holds open, reads only (`Ontic.Fleet.Line`), and the machine that answers checks it like a request with an agent key. Requests of the owner's pages go out on the same stream (`Ontic.Fleet.Transport.Line`) and run through the other machine's own agent endpoint, only for routes on a fixed list (`OnticWeb.Peer.LineRoutes`) and only while its link lets this machine connect. A second tunnel back through the first one was turned down: it would give the machine that cannot connect every route of the other one.
- `Ontic.Fleet.Peer` broadcasts only on `fleet`. The events endpoint follows only local topics (attention, threads, workers), never `fleet`, so two peers watching each other cannot echo.

## Consequences

- The agent endpoint keeps one listener on loopback. A peer reaches it as a local client of the peer's own sshd, so FortiClient and Netskope see one SSH connection and nothing else.
- Adding a peer takes three manual steps on each side: a dedicated key pair, the pinned authorized_keys line and the shared bearer file. Ontic never writes authorized_keys or a key.
- A stolen tunnel key opens one port on the peer's loopback and runs no command. A stolen bearer without the tunnel reaches nothing, since 4849 is not on the network.
- A follower ship restarts the peer's release. The tunnel stays up, the event stream drops, and the 30 s grace window keeps the peer Online while it reconnects.
- Per-call latency is the network round trip, and the snapshot is capped at 256 KiB so a busy peer cannot stall a page.
