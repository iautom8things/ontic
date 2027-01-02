# Access: login, endpoints, tailnet node and database roles

Only the owner reaches Ontic. It holds the ontology of their work, runs agent sessions under their profile homes and keeps drafts that speak for them, so every way in needs their identity or a credential that only Ontic hands out.

There are four ways in. The browser endpoint, `OnticWeb.Endpoint` on 127.0.0.1:4848, serves pages to them at the desk and, through Ontic's own tailnet node, on their phone. The agent endpoint, `OnticWeb.AgentEndpoint` on 127.0.0.1:4849, serves `/mcp`, `/gate`, `/healthz` and `/ops/*` to local agents and ops scripts, and nothing proxies it. The tailnet node serves 4848 and nothing else. The production database, ontic_prod, takes two roles, each with a password.

Two endpoints, because tailscale serve proxies from 127.0.0.1. A loopback check on a single endpoint cannot tell a tailnet visitor from a local agent (04a T6). A second listener that no serve mapping reaches makes "loopback only" true. The browser endpoint also answers 404 for the agent and ops paths, so a routing mistake on either side cannot expose them. `/ops` takes the bearer in ~/.config/ontic/ops.key, compared in constant time.

A tailnet node of its own, because homebox's OS tailscaled sits on the Northwind work tailnet while their phone stays on the personal tailnet (05 Q1, 07 Q1). Ontic runs a userspace tailscaled on the personal tailnet, a copy of Clay's LaunchAgent with its own state dir and socket, and serves https://ontic.<personal tailnet>.ts.net to 127.0.0.1:4848. They open one auth URL at A4. If the node ever fails them, their fallback is switching tailnets, and A4's gate stays as written.

One owner signs in with a password (phx.gen.auth with registration, email change and magic links removed). The cookie and the token both last 60 days, so the phone stays signed in (04d M2). A signed-out deep link, such as a card link from mcpd or Slack, lands on its target after sign-in. There is no rate limit and no lockout. Behind tailscale serve every request comes from 127.0.0.1, so a per-IP limit would put the owner in one bucket with every local process (04c B2). A request that came through tailscale serve must carry the configured `Tailscale-User-Login`, and the refusal names the missing or wrong header in one line (04d L6). A request straight to loopback skips that check and still needs the password, because local agents can reach 127.0.0.1.

Homebrew's Postgres trusts every local connection, and every agent runs as the same OS user, a superuser (04a T3). bin/ontic-db-setup puts ontic_prod lines ahead of the trust lines: scram-sha-256 for ontic_owner and ontic_app, then reject for every other role, over the socket and 127.0.0.1. ontic_app runs the release and is neither superuser nor table owner, since an owner can disable its own triggers. Dev and test keep trust. Boundary: a superuser can still alter ontic_prod from another database. The threat model is cooperative, fallible agents.

Keys and passwords live in ~/.config/ontic/ (mode 600). The sign-in password lives in 1Password, and `users` holds only its bcrypt hash. The release runs no `op` at boot, so a reboot needs no Touch ID.

Intent: a coworker, a device without their tailnet login, or a local process without the right credential gets nothing. The owner signs in once on their phone, without switching tailnets, and stays signed in for 60 days.

Stages A0 (database roles), A1 (two endpoints and the ops bearer), A3a (sign-in and the tailnet header check), A4 (the tailnet node) B2 (the browser endpoint refuses `/mcp`) and FC2a (peers read each other over a pinned SSH tunnel, behind a peer key) advance this subject. Tool grants and the MCP protocol, the gate's classifier, the ledger's triggers and grants on `changes`, the theme cookie and ontic-ship's smoke belong to other subjects.

```spec-meta
id: ontic.access
kind: policy
status: draft
summary: "Only the owner reaches Ontic. The browser endpoint on 127.0.0.1:4848 is the only tailnet serve target and answers 404 for /mcp, /gate, /healthz and /ops/*; agent and ops routes live on 127.0.0.1:4849, and /ops needs the ops.key bearer compared in constant time. One owner signs in with a password; remember-me and token validity last 60 days and a signed-out deep link returns to its target. A request that arrived through tailscale serve must carry the configured Tailscale-User-Login, and the refusal names the missing or wrong header. Ontic runs its own userspace tailscaled node on the personal tailnet that serves only 4848. ontic_prod accepts only ontic_owner and ontic_app with passwords, and pg_hba rejects every other role."
surface:
  - lib/ontic_web/endpoint.ex
  - lib/ontic_web/agent_endpoint.ex
  - lib/ontic_web/agent_router.ex
  - lib/ontic_web/peer/peer_auth.ex
  - lib/ontic_web/peer/scope.ex
  - lib/ontic_web/peer/whole_machine.ex
  - lib/ontic_web/peer/page_link.ex
  - lib/ontic_web/peer/page_controller.ex
  - lib/ontic_web/page_endpoint.ex
  - lib/ontic_web/page_router.ex
  - lib/ontic_web/peer_ui.ex
  - lib/ontic_web/peer/relay.ex
  - lib/ontic_web/peer/linked_socket.ex
  - lib/ontic/fleet/dial.ex
  - lib/ontic/fleet/managed_links.ex
  - lib/ontic_web/peer/agent_may.ex
  - lib/ontic_web/peer/read_controller.ex
  - lib/ontic/ops/key.ex
  - lib/ontic_web/user_auth.ex
  - lib/ontic_web/plugs/loopback_only.ex
  - lib/ontic_web/plugs/tailnet_user.ex
  - lib/ontic_web/controllers/setup_controller.ex
  - lib/ontic_web/controllers/user_session_controller.ex
  - lib/ontic_web/live/login_live.ex
  - lib/ontic_web/live/setup_live.ex
  - lib/ontic/identity.ex
  - lib/ontic/accounts.ex
  - lib/ontic/accounts/setup_claim.ex
  - lib/ontic/accounts/user.ex
  - lib/ontic/accounts/user_token.ex
  - lib/ontic/accounts/device.ex
  - lib/ontic/accounts/devices.ex
  - lib/ontic/accounts/scope.ex
  - config/runtime.exs
decisions:
  - ontic.decision.postgres
  - ontic.decision.split_endpoints
  - ontic.decision.fleet_transport
  - ontic.decision.gate_over_protocol
  - ontic.decision.test_tiers
  - ontic.decision.one_shared_project
  - ontic.decision.peer_ui_embed
  - ontic.decision.trusted_devices
```

```spec-requirements
- id: ontic.access.req.loopback_listeners
  priority: must
  statement: "In the release, the browser endpoint (`OnticWeb.Endpoint`) binds only 127.0.0.1 on BROWSER_PORT (4848 by default) and the agent endpoint (`OnticWeb.AgentEndpoint`) binds only 127.0.0.1 on AGENT_PORT (4849 by default). The LaunchAgent sets both from the instance file. Whatever ports they name, neither endpoint binds an address other than 127.0.0.1, and a connection to either port on any other address of the host is refused. The agent listener requires a loopback address and any Origin must be local. It refuses forwarding headers and accepts loopback Host names plus peer for older Fleet clients. The raw Host must agree with the request authority. HTML refusals retain the root layout and can load the public stylesheet."
- id: ontic.access.req.browser_refuses_agent_paths
  priority: must
  statement: "The browser endpoint answers 404 for `/mcp`, `/gate`, `/healthz`, `/ops` and every path under `/ops/`, and for `/peer` and every path under `/peer/` (ontic.decision.fleet_transport), for any method, whether the request came straight to loopback or through the tailnet URL with the configured login, and whatever cookie, session bearer or ops key it carries. The 404 body holds nothing from the agent endpoint: no release sha and no `/healthz` field."
- id: ontic.access.req.credentials_stay_on_their_endpoint
  priority: must
  statement: "A browser session cookie never authenticates an agent route, and a session bearer or the ops key never authenticates a page. A request to `/mcp` or `/gate` on the agent endpoint that carries the owner's valid session cookie and no session bearer is refused with 401 and runs nothing. A page request on the browser endpoint that carries a valid session bearer or the ops key and no session cookie is redirected to /login."
- id: ontic.access.req.ops_bearer
  priority: must
  statement: "Every `/ops` route on the agent endpoint requires `Authorization: Bearer <key>`, where the key equals the contents of ~/.config/ontic/ops.key, compared in constant time. A missing, empty or wrong key gets 401 and the route's action does not run. When ops.key is missing or empty, every `/ops` request is refused, including one that sends an empty bearer. The key file is read on every request, so a new key works without a restart, and a 401 body names what was wrong without the key."
- id: ontic.access.req.owner_identity
  priority: must
  statement: "The one owner can configure display name, mark, House speaker, board labels, hidden skills (`Ontic.Identity.hidden_skills/0`, while `Ontic.Runtime.Launch.hidden_skills/0` suppresses no skills at launch), file roots and the Operator checkout in identity.json. The file must contain a JSON object. Display names cannot start with whitespace because the first character supplies the default mark. Starter copy and tool descriptions omit private names. Home and Work read their existing owner label, remote archive instructions and named Jira profile from host defaults. Public builds replace those defaults before compilation. Display strings never grant authority."
- id: ontic.access.req.owner_spellings
  priority: must
  statement: "Ontic stores the owner as `owner` and a session the owner ended as `ended_by_owner`, in ledger changes, turns, inbox messages, grades, sessions, watches and eval runs, and sends peers the same words. Releases through 0.1.6 wrote the first user's name in both. `Ontic.Compat.LegacyOwner` alone knows those spellings: it reads one from a stored row, a peer, a queued job, a quote or a bookmarked filter as the current word, and query filters name both. A migration rewrites stored rows while the previous release serves, keeps every id, time and explicit peer id, and changes nothing on a rerun. The database checks still accept the old spellings, so the previous release can write them before the switch and after a rollback."
- id: ontic.access.req.single_owner
  priority: must
  statement: "Ontic has exactly one user, the owner, enforced both by an advisory-locked transaction in `Ontic.Accounts` and by the unique singleton index `users_single_owner_index` on `users ((true))`. The browser endpoint has no registration, email change, password reset or magic-link route, so the phx.gen.auth paths `/users/register`, `/users/settings` and `/users/log-in/<token>` answer 404. Creating a user while the owner exists returns `{:error, :owner_exists}` and inserts no row, and creating the owner atomically consumes any pending setup claims."
- id: ontic.access.req.loopback_owner_claim
  priority: must
  statement: "For missing, expired or locked codes, setup notices and errors use the same runtime-specific command as sign-in. On a fresh install with no owner, `Ontic.Accounts.issue_setup_claim/1` stores only the SHA-256 digest of a single-use 10-minute setup claim code (invalidating any prior unconsumed claim), and `Ontic.Release.bootstrap_claim/0` prints the raw code once to local stdout without logging it or putting it in a URL. `/setup` (`OnticWeb.SetupLive` and `POST /setup` via `OnticWeb.SetupController`) accepts claims only over direct loopback (`OnticWeb.Plugs.LoopbackOnly`, refusing non-loopback IPs, non-loopback hosts or origins, and any forwarding, proxy, or Tailscale identity header with 403 before any form renders) with CSRF protection and LiveView WebSocket loopback checks. `Ontic.Accounts.claim_owner/3` atomically verifies the digest in constant time under a transaction advisory lock, creates the single owner, and consumes the claim in the same transaction; failed guesses persist attempt counts and lock after 5 tries, expired or replayed claims fail, and `/setup` returns 404 immediately once an owner exists."
- id: ontic.access.req.claim_preset
  priority: must
  statement: "The Claim Ontic page asks how agents work on this computer, under the password fields, with Standard picked and Locked beside it. Open is not offered. It stands on /settings/safety. Each choice says what it means, and Standard says that Codex works in its own folder without asking only where Ontic starts Codex in its sandbox. `Ontic.Accounts.claim_owner/3` takes the pick as `:preset` and saves `safety_preset`, the workspace `permission` as ask and the preset's value for each switch of the machine (`Ontic.Safety.Presets.at_claim/1`) in the transaction that creates the owner. Agents made from then on ask first. A claim that is refused saves none of it, and the page comes back with the pick as it was. Any other value is refused before the setup code is looked at. A claim without the pick and `create_owner/1` save no setting, and a machine that has an owner is never asked."
- id: ontic.access.req.password_sign_in
  priority: must
  statement: "POST /login with the owner's email and correct password creates a session token, sets the session cookie and redirects. A wrong or empty password creates no token, sets no session and shows the form again with an error. The users table holds only a bcrypt hash of the password, never the password."
- id: ontic.access.req.sixty_day_session
  priority: must
  statement: "Every sign-in sets the remember-me cookie with a max age of 60 days (5,184,000 seconds), and a session token authenticates for 60 days from its insert. Both ages come from one constant, Ontic.Accounts.UserToken.session_validity_in_days/0. A token 59 days old still signs the owner in. A token 61 days old does not, and the request is redirected to /login. A page GET with a token a week old or more gets a fresh token and cookie, so a device in use stays signed in. A POST or DELETE keeps the token it carries. A widget frame URL requires the login that rendered it and the same domain focus. The URL survives token renewal within that login. A second login by the same owner cannot reuse it."
- id: ontic.access.req.deep_link_returns
  priority: must
  statement: "A signed-out request for any route in the authenticated live session redirects to /login and stores its path and query string. The next successful sign-in lands on that exact path and query string. With no stored target, sign-in lands on /."
- id: ontic.access.req.no_lockout
  priority: must
  statement: "Sign-in has no rate limit and no lockout. After 20 wrong passwords in a row from 127.0.0.1, the correct password signs in on the next attempt, and no response offers a too-many-attempts state."
- id: ontic.access.req.tailnet_login_required
  priority: must
  statement: "A browser request that arrived through tailscale serve, recognized by a `Tailscale-User-Login` header or by a header from the forwarding set, gets the sign-in form or a page only when it carries exactly one `Tailscale-User-Login` header and its value equals the configured login; two or more such headers never match, and the refusal names every value seen, comma separated. The login counts only when Host is the name in the tailnet URL. At any other Host, or with no tailnet URL, the answer is a plain 403 that is the same for every login. OnticWeb.Plugs.TailnetUser reads the login, the URL and the forwarding set from app config on every request; A4 points the first two at ~/.config/ontic/tailnet_login and ~/.config/ontic/tailnet_url. No S0 spike covered tailscale serve, so the forwarding set defaults to X-Forwarded-For, X-Forwarded-Host, X-Forwarded-Proto, Forwarded and Tailscale's other identity headers, also when the config sets it to nil, and A4's smoke checks it against the real serve. Any other such request gets 403 before a form renders, with one line that names the header: a wrong value as `Tailscale-User-Login: <value seen>`, a missing one as 'This request came through the tailnet with no Tailscale-User-Login header.' An unset or empty configured login matches no request. A request straight to loopback with none of those headers skips this check and still needs the password."
- id: ontic.access.req.forged_login_not_trusted
  priority: must
  statement: "A client cannot choose the `Tailscale-User-Login` value Ontic checks. A request sent through the tailnet URL with the header forged by the client either gets 403 naming the forged value, or reaches Ontic with the sending device's own login because tailscale serve replaced the header. A forged value equal to the configured login never opens the form for a device whose own login differs."
- id: ontic.access.req.tailnet_node_serves_browser_only
  priority: must
  statement: "Ontic's tailnet node is its own userspace tailscaled on the personal tailnet, with the hostname the instance file's tailnet_hostname names (`ontic` when it names none), its state and socket under ~/.local/state/tailscale-ontic, run by a LaunchAgent of its own. bin/ontic-tailnet installs that LaunchAgent rendered from $HOME, so its template names no home directory. Its serve config proxies to the browser endpoint, http://127.0.0.1:4848 unless the instance file names another browser_port, and to nothing else; the agent port never appears in it. Through the tailnet URL, `/mcp`, `/gate`, `/healthz` and `/ops/ping` answer 404. bin/ontic-tailnet runs every tailscale command against that node's socket, so it adds no serve mapping to homebox's OS tailscaled (the work tailnet) or to Clay's node, and a second run changes nothing. It writes the node's https URL to ~/.config/ontic/tailnet_url and, when that file is missing or empty, the node owner's login to ~/.config/ontic/tailnet_login. The node also runs a SOCKS5 proxy on 127.0.0.1:4850, so homebox reaches the tailnet URL as the node for the ship's and the host smoke."
- id: ontic.access.req.socket_origins
  priority: must
  statement: "The browser endpoint's LiveView socket accepts HTTP origins for 127.0.0.1 and localhost on the configured browser port (default 4848). It also accepts the tailnet URL, which the release reads from ~/.config/ontic/tailnet_url at boot. A socket connect with any other Origin is refused. Without that file only the two loopback origins connect by default. Explicit trusted_proxy mode adds exact HTTPS origins after ingress credential and protocol checks. Both HTTP and socket upgrades reject unexpected forwarding headers before dispatch. A proxy Origin requires authenticated proxy ingress even on a direct loopback upgrade."
- id: ontic.access.req.tailnet_opt_in
  priority: must
  statement: "bin/ontic-tailnet runs only on a host whose ~/.config/ontic/instance sets tailnet_opt_in true. Otherwise, a missing instance file included, it exits 1 before it runs any tailscale or launchctl command or writes any file, and says how to opt in. bin/ontic-ship skips the tailnet smoke on such a host (ontic.deploy.req.tailnet_smoke)."
- id: ontic.access.req.db_setup_prod_only
  priority: must
  statement: "bin/ontic-db-setup --prod-only, for a host that only runs the release, sets up ontic_prod, ontic_owner, ontic_app and the pg_hba lines exactly as a plain run does on the cluster PGHOST and PGPORT name, and creates neither ontic_dev nor ontic_test. It combines with --reset-passwords; any other argument, or one given twice, prints the usage and exits 2."
- id: ontic.access.req.prod_roles_only
  priority: must
  statement: "ontic_prod accepts a connection only as ontic_owner or ontic_app, each with its password (scram-sha-256), over the Unix socket, 127.0.0.1 and ::1. pg_hba rejects every other role for ontic_prod on all three, including the OS user's role, which is a superuser. ontic_dev and ontic_test keep trust."
- id: ontic.access.req.app_role_limited
  priority: must
  statement: "ontic_app is not a superuser and owns no table in ontic_prod. ontic_owner owns the tables and runs migrations, and the running release connects as ontic_app. ontic_app may use ontic_prod's public schema but create nothing in it, so it can never come to own a table: bin/ontic-db-setup builds ontic_prod from template0 and exits 1 when ontic_app could create there. As ontic_app, `ALTER TABLE ... DISABLE TRIGGER` and `SET session_replication_role = replica` fail."
- id: ontic.access.req.sqlite_no_owner
  priority: must
  statement: "A SQLite build has no database roles. `Ontic.Release.migrate/0` and `Ontic.Release.bootstrap_claim/1` read no ontic_owner.password there, the release boots without ontic_app.password, and its store is the file ontic.db in Ontic's state directory, which each migrate sets to mode 600."
- id: ontic.access.req.db_setup_idempotent
  priority: must
  statement: "bin/ontic-db-setup is idempotent. A second run exits 0, leaves pg_hba.conf byte for byte as the first run left it, with one copy of Ontic's ontic_prod lines, and leaves both password files unchanged. The password files, ~/.config/ontic/ontic_owner.password and ~/.config/ontic/ontic_app.password, have mode 600, and the script never prints a password to stdout, stderr or a log. When a role exists and its password file is missing, the script exits 1 without setting a password unless it is given --reset-passwords, which sets a new password on both roles and writes each file once its role has it. ontic_app gets read and write on the tables ontic_owner creates through default privileges only, so a second run leaves table privileges as it found them and a REVOKE a migration made stays in force. A PGPASSWORD in the environment does not replace the password files."
- id: ontic.access.req.secrets_at_rest
  priority: must
  statement: "The release reads its secret key base, the ops key and the ontic_app password from files in ~/.config/ontic/ (mode 600), and the tailnet login and URL from ~/.config/ontic/tailnet_login and ~/.config/ontic/tailnet_url. Booting runs no `op` command, so a reboot needs no Touch ID. A missing secret key base or ontic_app password file stops the boot with a message that names the file and holds no secret value."
- id: ontic.access.req.sign_out
  priority: must
  statement: "DELETE /logout deletes the session's token at any age, so the cookie it set no longer authenticates, and disconnects the open live pages of its device (ontic.access.req.device_list). When the token cannot be deleted the request fails, so nobody believes they signed out. The next page request with that cookie redirects to /login."
- id: ontic.access.req.device_list
  priority: must
  statement: "Each browser, phone and app that signs in is one device (Ontic.Accounts.Devices): the devices row its session token points to, with a name made from the user agent, such as 'Safari on iPhone' or 'Ontic app on Mac', or the owner's own. A fresh token of the same browser keeps its device. A sign-in from before the list gets its device with its next page, so an update signs nobody out. When a device was last seen is written at most once an hour. users_tokens holds only the SHA-256 of a token. The migration hashes the tokens that are there, and each start hashes those an older release wrote meanwhile. An older release knows no hashed token, so after a step back each browser signs in once with the password. Removing a device deletes its tokens, disconnects its open pages, also the frame of a linked machine, and touches no other device. The hashes of removed tokens stay for 60 days in removed-sign-ins.json (mode 600) in the state directory, and each start deletes those tokens before it serves a page, so a restored backup brings no removed device back. A restore into a new home has no such file, so there the devices removed after the backup are back until the owner removes them again. A device leaves with its last token, 60 days after that began. Nothing here stops a sign-in or a start: when the list or the file cannot be read or written, Ontic logs one line without the token and goes on. The token of a page capture is no device."
- id: ontic.access.req.sign_in_states
  priority: should
  statement: "The sign-in page renders outside the shell, with the owner's email read only, one Sign in button and the line 'You stay signed in on this device for 60 days.' While posting, the button reads 'Signing in' and is disabled. An empty password shows 'Enter your password.' and attempts no sign-in. A wrong password shows provider-neutral recovery guidance ('Wrong password. Check your password manager.'). A signed-out deep link's stored target shows above the form as 'Sign in to open the link you followed: <path>', and sign-in lands on it. A signed-in owner who opens /login lands on /. Before the owner exists the page says so and shows no form. It directs the owner to run `ontic setup-code` for launcher installs, `mix ontic.dev.setup` in public development checkouts or `ontic-bootstrap` on other hosts and open the printed loopback address. Both steps happen on the computer running Ontic."
- id: ontic.access.req.peer_agent_acts
  priority: must
  statement: "Three flags in a machine's peers.json entry say what its agents may do here: may_write_here, may_ask_here and may_start_here. One that is missing is what may_call_here is, so a file from before them allows what it did. The agents of a machine that peers.json does not list may do none of the three. OnticWeb.Peer.AgentMay checks them on every /peer/v1/agent route by its decoded path, a later one included: a GET needs ask and so do POST events/check and events/read, which start nothing, POST workers/message and messages/deliver need write, and every other POST needs start. A call that may not answers 422 with a sentence that names what is off and says that the owner can allow it in this machine's link. When the list of threads is refused and writing is not, the sentence goes on with the project leads that machine may write to, each as `<machine>/<id>` with its name and project, those of the key's domain and over a link with one domain what `ontic.access.req.shared_project` opens, and no word of the rest. A machine may still ask about, read and stop a worker it started itself, and ask what became of its own start id, so turning starts off leaves none running that it cannot end. Writing covers the messages this machine fetches (Ontic.Fleet.Outbox.pull/2) and the other machine's words in a notice that wakes an agent. A message to an agent goes to a conversation that exists, waking or resuming it or giving it a new session, and opens no thread. One that would set an ended worker to work again needs start, unless that machine started it. A worker that runs or waits takes messages with write alone. The facts of shared projects need ask too (ontic.platform.fact_sync), and no call from that machine. The operator key, signed facts and session pulls keep asking may_call_here alone. A release that does not know the flags reads may_call_here, so with that false it refuses all three."
- id: ontic.access.req.peer_bearer
  priority: must
  statement: "Every `/peer/v1` route on the agent endpoint runs behind OnticWeb.Peer.PeerAuth. A request names the calling machine in `x-ontic-peer` (lowercase letters, digits and single dashes) and carries `Authorization: Bearer <key>`, compared in constant time with Plug.Crypto.secure_compare/2, never with ==, against the files kept for that machine in the config directory: peers/<peer>.key for the operator scope, peers/<peer>.agent_work.key and peers/<peer>.agent_personal.key for agents. A missing name, a missing, empty or wrong key, the ops key and the browser's session cookie get 401 and the route does not run. A machine whose peers.json entry says `may_call_here` false (ontic.platform.peer_registry) gets the same 401 and the same words as a wrong key for the operator scope, even with the right key, after the same key comparisons, and for the agent scopes when its agents may do nothing here (ontic.access.req.peer_agent_acts), as those of a machine that peers.json does not list; so does every machine while peers.json cannot be read, and one whose entry was refused, since either could hide that setting. A retired machine whose link is not on again (ontic.platform.copy_retire) gets that 401 for every scope. A match binds peer_name, peer_scope and peer_domains (the caller's allowed domains in this machine's peers.json, none when it lists it not). A listed machine that comes with the agent key of a domain its link does not have, work or personal, gets 422 and a sentence that says so, and the route does not run. The FC2a read routes take the operator scope only, so an agent key gets 403 on /peer/v1/snapshot, /events, /projects/:slug, /sessions/:id and /tickets/:ref. The key files are read on every request, so a rotated key works without a restart. The two streams that stay open, /events and a thread's, ask again at once when the owner changes a link and with each heartbeat, and end when the key or the right to call is gone. A thread's ends too when the link's domains or what it gets of shared projects are not as at its start, while /events goes on, since it names nothing of a domain. In a quiet boot (ontic.platform.quiet_boot) every route answers 503 and reads no key."
- id: ontic.access.req.link_without_domain
  priority: must
  statement: "A machine that has an operator key here while peers.json does not list it has a link with no domain, which Ontic logs once for each start. OnticWeb.Peer.Scope decides it before any controller. Such a machine gets 403 and one sentence that says that no domain is ticked for it and where the owner can link it, on every operator route but these: its messages with their files and receipts, the event stream and the answers it sends over it (ontic.platform.open_line), the snapshot, and the owner's one update of all machines. The snapshot says that this machine is there, which build it runs and what its Ontic can do, so the pages there ask and read that sentence. It names no row, agent, worker, project, board, login, profile, skill or server. A route that joins the open ones carries nothing of this machine, and a test walks them all."
- id: ontic.access.req.one_domain_link
  priority: must
  statement: "A machine whose peers.json entry allows one domain reaches only that domain with its operator key, on every operator route. OnticWeb.Peer.Scope, a plug in the one pipeline of these routes, decides it from a table that names what each route is about, and a route without an entry answers every machine 403. The plug finds the route by the decoded path, as the router does. A thing's domain is its project's, and only without a project its login's: a thread of a personal project on a work login is personal. Ontic's own agents, and what else has no domain, are left out. One thing of theirs goes out, and only from a machine that serves a single domain (`Ontic.Instances.local_domains/0`), over a link for that domain: a card or an approval that one of them raised outside any project shows in the snapshot and in `status.waiting` and is answered there. It stays here when its session, thread or login, or a project, agent, session, thread, fact or domain that it names, is of the other domain, and so does a message that waits between two agents. Their chats stay here, and so do questions about such a card. A machine with both domains sends none of it. A thing of the other domain and one that is not here get the same answer, which names neither: 403, 404 for a session and 410 for a waiting row. The snapshot leaves such rows out with no count of them, and names only that domain's boards and logins. No other answer names a login, project or agent of the other domain either: a thread's model switch, Retry list and project list leave them out, its own login goes unnamed when it is of the other domain, a sender there reads as another agent, and a message that waits between both domains stays here. An unmapped login counts as work. What people and agents wrote in a thread crosses as they wrote it. Message search finds nothing that was said while a thread was in a project of the other domain, also where the conversation came along and shares one transcript with what was said since: each message is of the session that had started last by then. A folder here goes by its name, on the thread's page, in the words about a move and in the record, and in the place menu by a key that this machine turns back into its path. What people, agents and their calls wrote keeps the paths in it. A start looks for its ticket on that domain's boards alone. Such a machine reads the version here. It approves and runs updates only where it manages this machine (ontic.access.req.manages_machine). Elsewhere it gets 403 that says to approve updates on this machine and names no domain, and the snapshot's capability `updates` says which of the two holds. One request passes over every such link: the owner's one update of all machines (ontic.web.shell.req.update_everywhere), with the build and the release files they saw. This machine's own updater finds and proves the build and compares the files, and the answer holds no number of agents. A thread that moves to a project of the other domain ends its stream. A machine with both domains sees everything. One that peers.json does not list sees nothing (ontic.access.req.link_without_domain). While peers.json cannot be read, no operator route answers. The agent keys' routes keep their own domain, and over a link for one domain that domain alone: with a personal key over a link for personal alone `status.threads` lists only what is known to be personal, a work project or agent as a filter reads as an unknown one, a work worker is not listed, read, stopped or written to and reads as none, and a work session is not there, on the routes and over the stream that the other machine holds open (`Ontic.Fleet.Line`). A pull request watch belongs to the thread, worker or agent it wakes, whatever its repository is, and a session to its project or its parent session's, whatever its login is. The one exception is a project the owner opened (ontic.access.req.shared_project). The logins of other services here, whether each is on, and the names in one cross only for that domain, also in a refusal. The prompt of a routine and the script and log of a command cross for a thing that is shared, and of a command's environment only the names, also for its form. Only a link that manages this machine (ontic.access.req.manages_machine) and may start work here writes a command here. A subscription to a service crosses only when the login it hears and the place it wakes are both of the link's domain (ontic.web.shell.req.linked_watches), and the snapshot holds none, only that this machine can answer for them. A list reads the same with and without a project of the other domain here, and naming one of its watches, sessions, repositories or projects reads as naming none. Only a project's set-up says that a short name is not free, since one name stands for one project here. An agent whose own project is of the other domain goes unnamed where it runs a thread of a project that the link sees: the thread goes by its title or its project, for the owner and for agents there, in message search too, where a hit of its own chat opens as a session. What the snapshot says of an update that waits holds no number of agents, unless that machine may run it. Cancel and Send now from another machine take the owner's own waiting messages alone."
- id: ontic.access.req.manages_machine
  priority: must
  statement: "Whether the owner on a linked machine manages this one is a flag of the link, `whole_machine` in peers.json (`Ontic.Instances.whole_machine?/1`, ontic.decision.one_shared_project). It opens its settings, programs, logins, MCP servers and updates, Check now, the autonomy of a project the link sees, and writing or testing a command here. The approval of an update asks for it on the route of Home's cards too, which an older Ontic uses. The autonomy of one agent does not take it: any link that may change the agent changes that as well (ontic.agents.linked_autonomy). No row of the database and no domain gives or takes it. The owner ticks it in the link's sheet, where a link with both domains starts with it and one that loses a domain loses it until they tick it again. An entry with no flag counts as on with both domains and as off with one. The first start on this Ontic writes the flag of each link once, by what the link could do until then (`Ontic.Fleet.ManagedLinks`): with one domain it is on where this machine served that domain alone and held nothing of the other one. A link for one domain hears of nothing of the other one with the flag either: the settings leave out its logins, MCP servers, GitHub account and a pick on such a login. The lists that hold both domains in one, which are people, merges, kinds of fact and what a sweep or a change of an agent needs, take the flag and a link that sees everything here (`OnticWeb.Peer.Scope.sees_all?/1`): both domains, or the only one that this machine serves with nothing of the other one here, no project, no worker, thread or session by its own domain, no saved board, also one that cannot be read, and no enabled login marked with it. An unmarked login does not count by itself, but a thread or session on one is work."
- id: ontic.access.req.setup_page_there
  priority: must
  statement: "GET /peer/v1/page/*path hands a setup page of this machine, with its sockets and assets, to a linked machine for a frame there (ontic.decision.peer_ui_embed). `OnticWeb.PageEndpoint` answers it, opens no port and knows only the pages in `OnticWeb.PageRouter`. It takes the operator key of a link that manages this machine and hides nothing of it, and answers 403 to every other one. The asking machine says in x-ontic-domains which domains it serves. One that serves no personal gets a page only where all that is here is work. The page comes without the rail, search, the sheets, what is about the browser, and other linked machines. Its paths start with /peer-ui/ and the name of this machine. Its browser holds a signed cookie that names the link, lasts 15 minutes from the last request and counts only with the key of that link. A request of the same link renews it also after that, and a socket needs one that still counts. While a page is open, `OnticWeb.Peer.PageLink` reads as its socket opens, at once when the owner changes a link here and every 15 seconds whether the link still allows it, and closes its sockets when not. What such a page signs counts on that endpoint alone. A page with a prefix tells its server only the time zone, the clock and the room of the window, and nothing else that the browser keeps, such as questions the owner asked."
- id: ontic.access.req.setup_page_way
  priority: must
  statement: "The browser endpoint carries /peer-ui/NAME/... to the linked machine NAME and back: a setup page, its assets and both sockets (`OnticWeb.PeerUi`, ontic.decision.peer_ui_embed). That machine does not ask who the owner is, so this one does. Each request needs the owner's sign-in here, or it gets 401. A socket also needs one Origin header that the LiveView socket of this Ontic takes (ontic.access.req.socket_origins), or it gets 403, and neither refusal reaches that machine. A socket passes frame by frame and holds no more than one. It closes when the owner signs out here, and closes with the code that machine sent, or 1012 when the way there broke. Of this Ontic's cookies only the choice of the theme goes there, and of that machine's only the pass of the page comes back. Opened by itself the address leads to the page around the frame. While the owner has Linked setup pages open in here off (ontic.web.shell.req.safety_page), every other request below it gets 403 and does not reach that machine, and an open socket closes at once. No page of this Ontic but a file of a thread is answered into a frame."
- id: ontic.access.req.linked_socket
  priority: must
  statement: "A browser here reaches a WebSocket of a linked machine through one relay (`OnticWeb.Peer.Relay`), which carries text and binary frames both ways as they came, also those that came with the answer, and knows nothing of what they say. It hands each frame on before it reads the next. It closes when the owner signs out here, with the code that machine sent after the frames before it, and with 1012 when the way there broke. The machine that answers holds such a socket only as long as the link stands (`OnticWeb.Peer.LinkedSocket`): it asks at the start, at once when the owner changes a link there and every 15 seconds whether that machine may still call, its key is the one that opened the socket, its domains and shared projects are the same, and whether the thing behind the socket is still open to it. It reads the files each time and nothing from the request. On a no it closes with 4404 and the reason not_allowed. A machine that is away is offline, and one that is there but only connects to this one is one_way (`Ontic.Fleet.Dial.way/1`), so a page can name which it is. Offline comes first."
- id: ontic.access.req.shared_project
  priority: must
  statement: "The owner opens one project to the machines whose link serves only the other domain with its autonomy key `linked_messages`, off by default (ontic.decision.one_shared_project). The project keeps its domain and the link its allowed_domains. `Ontic.Projects.Shared` answers whether such a link may see a thing, and the snapshot, the routes, their streams, the lists for agents and the messages all ask it. What nobody opened is refused. A thing is open when the project of the thing and of its agent, each project that agent leads and each project that a session of it ran in is of the link's domain or opened, and one of them is opened. The same holds for each project that the thread, the worker or the agent left: the database keeps those in `former_projects`, append-only, in the statement that changes the project, and one that is gone counts as closed. An agent that led a closed project before keeps its own chat closed, and its threads are judged by themselves. Ontic's general agent, known by its slug, counts as of no closed project while it has none itself: its threads are judged by themselves and its own chat is closed. A thread that came from another machine is closed, with or without a conversation, and so is one whose conversation was imported from the disk. So what also belongs to a closed project is closed, and what has no project is closed. Open are: the project, its lead, its agents' own chats, its threads and its workers in the snapshot, each marked `shared` with its own domain and sent only to a reader that asks with `shared=1`; reading a thread, its live stream, writing to it, and in its composer stop, cancel, send now and take back; the owner's files: those they attach to a message there, or send with an annotated page, and reading any file on a message of the owner's in such a thread, whichever of the two machines they wrote it on; what an agent shows the owner there, at `messages` too: the pictures, pages, charts and files of a question that such a link may read, answered or not, and in the thread the pictures of `thread.show_image` and `media.generate_image`, the parts of `thread.show_part` and the lines of `thread.show_file`, each found by the question or thread that carries it and never by its id alone (`OnticWeb.Peer.ShownFiles`), with the names of files and no path; a file that such a question names without a copy, copied when it is opened there, unless it lies in a project the link may not see or in the attachments of a chat of the other domain (ontic.attention.question_shows); messages between agents both ways; `status.threads`, and `workers.status` with an opened worker's ticket, title, project and state alone. So is what its threads ask the owner: the questions, holds and drafts of a session it opens, a helper's in the thread that asked for the helper, stand in the snapshot's waiting list and in the sidebar, on Home and in the thread there, and take the owner's answer, by one rule (`OnticWeb.Peer.Scope.opened_rows/2`). A decision card of an opened thread can be read by its ref by the same rule, also once it is answered. One that is of a closed project too stays here: a decision for it, a routine for its agent, a draft that cites a fact of it, about something of it or of no project, a message that waits between two agents, and a change of a setting. A thread or a worker reads Waiting on you over a link with one domain only when that list has something of it, the stream says of a waiting turn only that it runs, and an answer by id to anything else hears 410 gone. The link's entry in peers.json here says in `shared_projects` how much of an opened project goes over: `messages`, which is all of the above and what a missing field, an unknown word and a new link mean, or `files`, which adds the diff of a thread, the files that a turn changed inside the folder of that diff, judged by their whole paths and left out when a whole path is missing or not absolute, with a number that counts those alone, and its councils with how the members stand and what they answered, or `full`, which adds what an agent did in a turn: the whole line of the turn, its Activity with each call and what came back, the work of its program and of subagents, the plan and the thinking, with the helpers it asked, whose threads open too, its Lineage and its Session info, the marks of the owner's turns, the cards that the snapshot lists in their places, waiting or settled, the summary of a compaction, and each session in the session reader, which goes on from this machine alone, with what is of opened projects alone in every list and count, and which lets the owner and their agents there start a thread in the project (POST /peer/v1/operator/threads, `thread.open` over the key of the link's own domain), on a login of the link's domain (`Ontic.Domains.for_link/2`) with no caution, since this level is the owner's yes to that. The page of such a thread there says `whole` beside `shared` and does what the owner does with it here: rename it, settle, snooze, pin and archive it and take that back, say how free its agent is, switch its model and login, read again which models there are, run a turn that ended early again, start a fresh session with its memory, end it, and read how its session does and what the thread used. A switch and a Retry offer the logins of the link's domain alone, and one of the other domain on which the thread runs is not named. The board of a swarm that such a thread leads goes along, with the owner's posts, Stop and Delete there: a member that works for a closed project or on a third machine goes by its handle and state, takes no post from there, and keeps Stop and Delete here. So do the artifacts of its threads, each with what it shows and its picture, in the tab of the thread and in the library (ontic.artifacts.linked_library), also from a link in a message: one that a closed project made too is in no list, mark, fact, source or swarm board and is refused by its key and for its picture, also after the thread that made it there moved (`OnticWeb.Peer.Scope.artifacts/2`). Below `full` the Artifacts tab of the thread there has one line, which says that they stay on this machine. So do the preview of its branch, when every project that has the folder is opened (`OnticWeb.ThreadLive.RemotePreview`), how many workers and flows it started that run, and after Stop the offer to stop what it started, all of opened projects alone. An open preview ends within 15 seconds when the link gets less (`OnticWeb.Peer.Scope.still?/2`). No act there moves a thread into or out of a project or to another folder, or makes it the lead. In the sidebar there its row says `whole` too: it has the same acts, but for Move to project and Edit agent, and the helpers that work for opened projects under it. The settled and snoozed threads of the project stand with the link's own ones and are counted with them (`OnticWeb.Peer.PutAway`). The pull request watches of its threads, agents and workers go along, on /prs there too, and the owner there starts, changes, checks and stops one, for a repository of an opened project that no closed project has (`OnticWeb.Peer.Scope.opened_repos/1`). The thread has its Ledger there, with the buttons of its rows and the numbers in its header (`OnticWeb.ThreadLive.RemoteTabs`): what waits by the rule of the snapshot's list, and the proposals, commitments, decisions, watches and routines that name an opened project or none, with a pull request only when no closed project has its repository. Every count is made of the rows that are left. Send in a new thread works in its message field (ontic.web.threads.req.linked_new_thread). `/decide`, `/remember` and `/btw` work there too. A decision and a sentence are the owner's and belong to the thread's project here, Undo takes back those alone, and `/btw` runs here on the thread's own login, which is not named when it is of the other domain. The page offers the three where `takes` has `commands`. A plain sentence that decides is saved there as on the thread's own page (ontic.web.threads.req.linked_owner_words). A fact that a message there cites has its chip, which opens the fact, when it is of an opened project or of the link's domain and about nothing of a closed one, and one of a closed project or of no project reads as unknown. The page of the project itself there says `whole` too. It has the description, the open commitments and proposals, the facts, the decisions with what a change affects, the timeline, the sources with their files and the archived threads, and it takes the owner's taps on them and a new decision. A fact about a thing of a closed project is in no list, count or answer there, and one about a thing of no project goes along with the project that has it (`Ontic.Ontology.of_domain/2`). Its ticket boards go along too, each under its own domain: the owner there reads, writes and syncs their tickets, and so do the agents there with bw.list, bw.show, bw.history and the ticket tools that act here, over the key of the link's own domain. A board that a closed project has too, or whose workers go to one, stays closed and answers as one that does not exist (`Ontic.Projects.Shared.boards/1`). Which boards the project has and the domain of a board are changed on this machine alone. capabilities.shared_tickets says that the machine gives them. Its workers go along with their whole rows, marked `whole` beside `shared`: the owner there starts one for a ticket of these boards or with a brief in the project, reads what it did, writes to it and stops it, and so do the agents there with the worker tools, over the key of the link's own domain. A start runs on a login of the link's domain. A ticket id that a board of the opened projects and one of the link's own domain both have starts from the opened one. A ticket of a closed project answers as one that does not exist, and so does a closed project in a brief. The settings of the project, its uploads, accounts, worktrees, backfill and imported archive stay closed. A named login of the other domain is refused, a closed project answers as one that is not there, and capabilities.shared_starts says that the machine takes such a thread (`Ontic.Instances.shared_projects/1`, read on each request). The owner sets the level in the link's sheet on this machine, on a link with one domain. For `full` the sheet says that it is meant for a project whose work is public, on which login the work runs, and that Activity can show something of a project that is not shared. No route sets it, so no agent and no other machine can. `OnticWeb.Peer.Scope` gives every route about a thread one line that says what it needs, and a test fails for a route without one. A diff goes over only when somebody opened every project that has the thread's folder, and at least one has it. A council says of a member at work only that it works, and names only members whose session is of opened projects. Everything else stays closed, a route or an act that somebody adds later too: every other file both ways (what an agent sends over the link, also with the owner's key when it names itself a `starter`, what an agent sent, read or made in the thread and did not show, and folders), a diff and a council at `messages`, tool calls, what subagents do, side chats, the artifacts and the ledger below `full`, at `messages` also how many files a turn changed, logins, folders, starts, stops, settings, moves, tickets, memory and message search. The sending machine sends of the page and the stream only the events and fields that are listed. A file that stays closed is named with the words that it opens on that machine only, in place of a picture. Such a thread takes the owner's files, unless its machine's Ontic is too old (`Ontic.Fleet.Protocol.too_old?/1`). A lead, a parent or a starter of a closed project is not named, and no count includes one. A message starts no ended worker of the project, and a lead with no session starts for one. Switching tells the linked machines at once, and an open stream asks again on each change that can close it and at each heartbeat, and ends when the answer is no or `shared_projects` changed. The reading machine shows such rows under All and under their own domain, draws no control the other machine would refuse, says on an open page that the thread is not shared any more and drops what it kept of it, but shows a message of the owner that was not taken, with its text. What people and agents wrote in the project's threads crosses as they wrote it, also where it speaks of another project, and the switch says so."
- id: ontic.access.req.peer_read_api
  priority: must
  statement: "The snapshot lists every open thread with a message, the off ones last and at most the newest 200 of them, and gives each agent open, pinned, pinned_at, created_at, project_slug and project_name, so the reading machine lists it as its own (ontic.web.shell.req.federated_views). An off thread that something live stands under counts with the live ones, so its row is not cut first, and neither is a pinned one. A stuck row says why in end_reason, which a row of an opened project leaves out. Each row also says what `Ontic.Threads.Tree` and `Ontic.Threads.Starter` know (started_by, starter_name, parent_thread_slug, opener, moved_to for a thread that went on on another machine, owner_last_wrote_at, unread_reply, active_descendants, which only an older reader draws, completed_24h, the same in eight parts of three hours in completed_3h, and completed_7d) and names its helpers that work or wait in helpers, each by id, title, label, harness, what it runs, presence and council, only those of a domain the key serves and none on a row of an opened project, leaving out what is empty or 0. unread_reply is set only on a thread the owner or a routine started or the owner wrote in. A worker's row has starter_name too. A key that does not serve a domain learns no parent, no starter's name and no count from it. It takes a thread's key from the row itself, with no query. OnticWeb.Peer.ReadController only reads. GET /peer/v1/snapshot answers this machine's own waiting items, the decisions whose answer the owner can still take back (`answered`, by the same domain rule, ontic.attention.decision_undo), agent states, workers, follower state without shas and capabilities (such as harnesses, profiles and whether mcpd cards work), leads (each open project of the domains the key serves and each project shared with it (ontic.access.req.shared_project), with its slug, name, domain, its repo or no_repo, and the slug and name of the conversation that leads it or null, also when that one is settled, and its lead_pin or null (ontic.agents.lead_pin); never cut) and its CPU load (host_load, ontic.platform.host_load) as JSON of at most 256 KiB; waiting items are never cut, only the largest details when nothing else is left to cut, those of snoozed items first, then of answered and waiting ones, and when the rest runs over, the steps of flows go first, then the pull request watches that ended, the finished workers, the other workers, the other watches, flows and agents, in each part the oldest first and each counted under truncated. active_workers_count says how many workers take a place there, also those that were cut, so a full machine does not look free. A row of an agent, a worker or a pull request watch leaves out what is null, false, 0 or an empty list, except open and lead, whose absence means an older Ontic. The time this takes grows with the size of the snapshot, not with the number of rows cut. GET /peer/v1/events streams server-sent events: ready when it opens, invalidate at most once per 200 ms after a change on the local attention, threads or workers topics or a committed change to a hold or a pending item, the same for a CPU load that enters another band or at most every 30 s while it only moves unless the reader asks for the event load (ontic.access.req.peer_snapshot_reads), and a comment heartbeat every 15 s; it never follows the fleet topic. GET /peer/v1/projects/:slug (a work or a personal project, only of a domain the key serves, else it answers as for a project that is not here), /sessions/:id (turns 50 a page, 200 at most, after a seq) and /tickets/:ref answer 404 for what this machine does not hold. A session of a domain the key does not serve answers the same. A ticket is looked up only on the boards of the domains the key serves, so another board never shows as a second match or a failed read, and the ticket names its project only when the key serves that too. Its domain is the one its worker would run in, and for a key that serves one domain always that one; the ticket read opens no pending item. The optional board_key query excludes unrelated repositories before reading saved refs. A deleted or non-Git saved board is absent. A catalog eviction for malformed refs preserves the hosted repository key from Git config. Scoped and bare lookups reject unreadable candidates, a non-regular HEAD file, symlinked Git metadata and symlinked or non-regular ref metadata with 503 before invoking Beadwork, even for missing tickets. A matching repository must also have the requested Beadwork history roots. Only a confirmed missing ticket returns 404. GET /peer/v1/messages?q= answers what Ontic.Search.Transcripts finds here, only in the domains the reading machine's key serves and none for a machine Ontic cannot place, and its query stays out of the request log. Ambiguity returns 409 and an incomplete board read returns 503, each with a reason. A found ticket and its newly claimed worker publish the same board key even before the catalog refreshes, so setup can compare claims across machines."
- id: ontic.access.req.machine_names
  priority: must
  statement: "Each machine has its own names for the others. A snapshot says the id of its machine (instance_id) and what this machine calls each one it knows, with the id behind each name (machines, `Ontic.Fleet.MachineNames.json/1`): itself and each linked machine whose own snapshot said its id, or the stream that it holds open here (?id=, ontic.platform.open_line), as this machine may read no snapshot of one that only connects to it. A link that serves one domain gets only the machines that serve it, and a link with none gets no name. `Ontic.Fleet.MachineNames.find/2` reads a name that an agent of a linked machine wrote: the id says which machine it is here, never the name alone. An older Ontic sends no ids, and then only the name that it has for itself is known."
  stability: evolving
- id: ontic.access.req.peer_snapshot_rest
  priority: must
  statement: "What a snapshot leaves out comes in pages: what it takes to stay under 256 KiB, and for a reader that asks with older=1 the workers and pull request watches that ended more than a day ago or before the last 20 that ended. These hardly change, so they cross once and not with each read. An older Ontic does not ask for that and gets them in the snapshot. So the other machine lists every thread, worker, flow and pull request watch, and every waiting item has its details and its buttons (`Ontic.Fleet.SnapshotRest`). The snapshot names at most 48 pages in rest, each by the digest of what it holds, in this order: the details of waiting items, agents, workers, flows, pull request watches, the details of answered and of snoozed items, and the steps of flows. A page holds about 48 KiB. A row larger than that has a page alone, and one over 2 MiB is not offered. GET /peer/v1/snapshot/rest/:page answers a page from the same build, for the same key and parameters, so a link gets nothing there that its snapshot could not hold. A page is kept for 30 seconds after the build that named it, so it can still be fetched when something changed since. The reading machine asks only for pages it does not have, and the rows that change least come first, so one new row brings one new page. It takes at most 10 seconds for all of them, puts them into the snapshot and lowers truncated by what came. In place of a page that is lost the reading machine keeps the rows and details it showed before, except those of a project shared with it, truncated counts what is still missing, and the next read asks for all again. A machine on an older Ontic names no pages and its counts stay."
- id: ontic.access.req.peer_snapshot_reads
  priority: must
  statement: "GET /peer/v1/snapshot carries an ETag over all but at, host_load, capacity and telemetry, and answers If-None-Match with 304, no body and those four in the header x-ontic-now. For a reader that asks with polls=1 the ETag also leaves out when mcpd last answered and when each active pull request watch was checked, and the header brings these times too (`Ontic.Fleet.SnapshotPolls`), so a check that found nothing new sends no snapshot. A header over 6,000 bytes is not sent, and the whole snapshot goes out in its place. The reader keeps the last snapshot as it came and puts it back on a 304, so what a tap of the owner changed ahead of the answer does not stay when the other machine has it otherwise; then its pages hear of it, and else they do not. A reader that sends no tag gets the full answer, and one whose machine sends none asks for the full answer. A build reads the domain of all pull request watches and whether its idle workers still work at once, and each answer is the one that a single look gives. Readers that ask at the same moment share one build (OnticWeb.Peer.SnapshotCache), only for the same focus, the same domains of the key, the same open projects and the same shared ones, read for each request. A build counts until something changes here, a worker's step and a poll included, so the read after an event never gets one from before it and a read without one builds nothing. What leaves the domain of a link ends the build at once: a login with another mark, a project with another domain or switch for linked machines, a thread in another project or on a login of the other domain, and an archived thread. What no event tells, such as the limits of a login, is read again after a minute. The load is not part of the build and is as of the answer. In the event stream a worker's step waits 1.5 s, and a checked pull request and a flow's next tool wait 30 s, each for the next invalidate if one goes out sooner. An invalidate for these alone says step in its data. While no page of the reading machine shows such a step (Ontic.Fleet.Peer.look/0) such a one waits there up to 30 s for the next other change, and a page that opens and shows one ends the wait. Only /workers, the page of a linked worker and a Lineage with a running linked worker show one, so any other open page leaves the wait as it is. Whatever else changes is read at once, also with no page open. A reader that asks for load=1 gets the CPU load, the capacity and the telemetry (ontic.platform.host_telemetry) in the event load, at once for a new band and else at most every 30 s and only when it is news (ontic.platform.load_news). One that does not, as an older release, gets an invalidate for them."
- id: ontic.access.req.peer_catalog
  priority: must
  statement: "GET /peer/v1/snapshot advertises only installed profiles enabled on the responding machine. Its capabilities name this machine's shared skills (skills) and mcpd mounts (mounts) from Ontic.HostCatalog's last scan, names only, read from memory. When the reading machine's key serves one domain (its allowed_domains in peers.json), mounts leaves out each mount that serves only the other domain (Ontic.HostCatalog.Mcp.serves?/3: an unfenced mount serves both, a fenced one the domains of the profiles it names, an unmapped profile counting as work), whatever focus the reader asks for, so a work-only machine never learns a personal mount's name; a key that serves no domain, as when peers.json does not list the reader, gets mounts and skills null. Each list is null until the catalog has scanned it without error, so the reader marks nothing missing from a list it never got. The event stream sends invalidate after a host catalog scan as well, so a peer's drift clears once the scan lands. With skills and mounts in it, the snapshot still fits the 256 KiB cap."
- id: ontic.access.req.peer_protocol_version
  priority: must
  statement: "The snapshot says how new its Ontic is in one integer, protocol_version (ontic.decision.linked_views_tier1). `Ontic.Fleet.Protocol` holds its steps, each with a number, a name and what came with it. They only count up, from 1, which stands for all that a capability told before. `Protocol.knows?/2` says by name whether a machine has a step, and one that sends no number has none. `Protocol.has?/2` says the same of a machine by its name, also of one that sends no snapshot: its open stream says the number (ontic.platform.open_line). test/support/peer_protocol.txt lists every /peer/v1 route and every field of the snapshot with the step it came with, and a test fails for one that is missing there. The test does not see a new field in the answer of a route. What a link may do and how a machine is set up stay capabilities, and a test fails for a new one that is not named there. One check, `Protocol.too_old?/1`, finds a machine that has to be updated first: it sends no number. The pages of linked machines name it in one line and ask it nothing, and its threads that are known stay. A page that changes something there asks `Protocol.takes_acts?/1`, which is false for a machine that is only read (ontic.platform.line_requests), however new it is. No capability says what a release can do."
- id: ontic.access.req.peer_build_and_flows
  priority: must
  statement: "GET /peer/v1/snapshot includes a safe `build` map (`sha`, `version`) from `Ontic.Updates.Host.current/0` (or the test-overridden local build) and active `flows` metadata (id, title, domain, mode, status, current_stage, stages_total, step counts, started_at, updated_at) filtered to the caller's allowed domains, with the flow's goal and for each step its name, state and one-line goal, activity and takeaway (ontic.workers.req.flow_lines). A link for one domain gets a flow only when its project or own domain, the session and the thread that started it are all of that domain (`Scope.flow?/2`), and the same holds for cancelling one, so what Ontic's own agents start stays here. It carries no flow definitions, context maps, whole prompts, whole outputs, tool inputs, or free-text errors. A snapshot over the budget drops the steps of flows before any row. `flows` participates in the 256 KiB truncation budget. GET /peer/v1/events also subscribes to `Ontic.Env.test_topic(\"flows\")` and flushes an `invalidate` event on flow changes. A step's next tool waits 30 seconds or for the next change."
```

```spec-scenarios
- id: ontic.access.scn.loopback_binds_only
  covers:
    - ontic.access.req.loopback_listeners
  given:
    - "the release running on homebox under its LaunchAgent"
  when:
    - "a host test connects to ports 4848 and 4849 on homebox's non-loopback address from `ipconfig getifaddr en0`, then sends GET /login to 127.0.0.1:4848 and GET /healthz to 127.0.0.1:4849"
  then:
    - "both connections on the non-loopback address are refused, GET /login answers 200 and GET /healthz answers 200"
- id: ontic.access.scn.browser_answers_404_for_agent_paths
  covers:
    - ontic.access.req.browser_refuses_agent_paths
  given:
    - "the owner signed in on the browser endpoint, a valid session bearer for session s1 and the ops key from ops.key"
  when:
    - "the browser endpoint gets GET /healthz, POST /mcp with `Authorization: Bearer <s1 token>`, POST /gate, GET /ops/ping and POST /ops/look with `Authorization: Bearer <ops key>`, each with the owner's cookie"
  then:
    - "each answers 404, and no response body contains the release sha from share/release.json"
- id: ontic.access.scn.cookie_and_bearer_do_not_cross
  covers:
    - ontic.access.req.credentials_stay_on_their_endpoint
  given:
    - "the owner signed in with a valid session cookie, and session s1 holding a valid bearer"
  when:
    - "POST /mcp and POST /gate go to the agent endpoint with the owner's cookie and no bearer, then GET / goes to the browser endpoint with `Authorization: Bearer <s1 token>` and no cookie"
  then:
    - "both agent requests answer 401 and no tool call or gate check is recorded, and GET / redirects to /login"
- id: ontic.access.scn.ops_key_checked
  covers:
    - ontic.access.req.ops_bearer
  given:
    - "ops.key holding a 32-byte random key in a tmp config dir"
  when:
    - "GET /ops/ping goes to the agent endpoint with no Authorization header, with `Bearer wrong`, and with the right key, and POST /ops/look goes with `Bearer wrong`"
  then:
    - "the first two pings answer 401, the third answers 200, POST /ops/look answers 401 with the look version unchanged, and a source scan of the ops plug finds `Plug.Crypto.secure_compare` and no `==` on the key"
- id: ontic.access.scn.ops_key_missing_refuses
  covers:
    - ontic.access.req.ops_bearer
  given:
    - "no ops.key file in the tmp config dir"
  when:
    - "GET /ops/ping goes to the agent endpoint with `Authorization: Bearer ` (empty) and with `Bearer anything`"
  then:
    - "both answer 401"
- id: ontic.access.scn.one_owner_only
  covers:
    - ontic.access.req.single_owner
    - ontic.access.req.loopback_owner_claim
  given:
    - "the owner owner@example.com exists"
  when:
    - "the browser endpoint gets GET /users/register, GET /users/settings and GET /users/log-in/abc123, and `Ontic.Accounts` is asked to create second@example.com"
  then:
    - "each path answers 404, the create returns `{:error, _}`, and the users table still holds one row"
- id: ontic.access.scn.password_signs_in
  covers:
    - ontic.access.req.password_sign_in
  given:
    - "the owner owner@example.com with the password `correct horse battery staple`"
  when:
    - "POST /login sends that password, then a fresh conn sends `wrong-password`, then one sends an empty password"
  then:
    - "the first redirects to / with a `session` token row and the session cookie set; the other two add no token, set no session and show the form with an error; users.hashed_password starts with `$2b$` and does not contain `correct horse`"
- id: ontic.access.scn.session_lasts_sixty_days
  covers:
    - ontic.access.req.sixty_day_session
  given:
    - "the owner signed in, with the token's inserted_at moved back 59 days on one conn and 61 days on another"
  when:
    - "each conn sends GET /"
  then:
    - "the sign-in response set the remember-me cookie with max_age 5184000, the 59-day conn renders the home page, and the 61-day conn redirects to /login"
- id: ontic.access.scn.deep_link_survives_sign_in
  covers:
    - ontic.access.req.deep_link_returns
  given:
    - "no session cookie"
  when:
    - "GET /look?x=1 redirects, then POST /login sends the owner's password; separately GET /?item=x does the same; separately POST /login is sent with no prior redirect"
  then:
    - "the first sign-in redirects to /look?x=1, the second to /?item=x, and the third to /"
- id: ontic.access.scn.many_wrong_passwords_no_lockout
  covers:
    - ontic.access.req.no_lockout
  given:
    - "the owner owner@example.com and a conn from 127.0.0.1"
  when:
    - "POST /login sends a wrong password 20 times, then the correct password once"
  then:
    - "the 21st request redirects to / with a new session token, and no response contains a too-many-attempts message or a retry-after header"
- id: ontic.access.scn.wrong_tailnet_login_refused
  covers:
    - ontic.access.req.tailnet_login_required
  given:
    - "tailnet_login holds owner@example.com, and the request asks for the host in tailnet_url"
  when:
    - "GET /login arrives with `Tailscale-User-Login: someone-else@example.com`"
  then:
    - "the response is 403, its body contains `Tailscale-User-Login: someone-else@example.com`, and `#login-form` is absent"
- id: ontic.access.scn.missing_tailnet_login_refused
  covers:
    - ontic.access.req.tailnet_login_required
  given:
    - "tailnet_login holds owner@example.com, and the request asks for the host in tailnet_url"
  when:
    - "GET /login arrives with the forwarding header `X-Forwarded-For: 100.101.102.103` from the recorded set and no `Tailscale-User-Login`"
  then:
    - "the response is 403 with the line 'This request came through the tailnet with no Tailscale-User-Login header.' and `#login-form` is absent"
- id: ontic.access.scn.right_tailnet_login_still_needs_password
  covers:
    - ontic.access.req.tailnet_login_required
  given:
    - "tailnet_login holds owner@example.com, the request asks for the host in tailnet_url, and there is no session cookie"
  when:
    - "GET /login and GET / arrive with `Tailscale-User-Login: owner@example.com`"
  then:
    - "GET /login answers 200 with `#login-form`, and GET / redirects to /login"
- id: ontic.access.scn.loopback_skips_header_check
  covers:
    - ontic.access.req.tailnet_login_required
  given:
    - "tailnet_login holds owner@example.com and no session cookie"
  when:
    - "GET /login and GET / arrive at 127.0.0.1:4848 with no Tailscale or forwarding header"
  then:
    - "GET /login answers 200 with `#login-form`, and GET / redirects to /login"
- id: ontic.access.scn.unset_tailnet_login_matches_nothing
  covers:
    - ontic.access.req.tailnet_login_required
  given:
    - "an empty tailnet_login file"
  when:
    - "GET /login arrives with `Tailscale-User-Login: owner@example.com`"
  then:
    - "the response is 403 and `#login-form` is absent"
- id: ontic.access.scn.forged_header_through_tailnet_url
  covers:
    - ontic.access.req.forged_login_not_trusted
  given:
    - "Ontic's node serving the tailnet URL and tailnet_login holding the owner's login"
  when:
    - "the A4 host smoke sends GET /login through the tailnet URL from the owner's device with `Tailscale-User-Login: forged@example.com`"
  then:
    - "the response is either 403 naming forged@example.com, or 200 with `#login-form`, which shows tailscale serve replaced the header with the device's own login; the smoke records which of the two it saw"
- id: ontic.access.scn.tailnet_node_proxies_4848_only
  covers:
    - ontic.access.req.tailnet_node_serves_browser_only
    - ontic.access.req.browser_refuses_agent_paths
  given:
    - "the serve status of homebox's OS tailscaled and of Clay's node captured before the run"
  when:
    - "bin/ontic-tailnet runs, then `tailscale serve status` is read on the socket under ~/.local/state/tailscale-ontic, and the owner's device sends GET /login, GET /healthz, GET /ops/ping, POST /mcp and POST /gate through the tailnet URL"
  then:
    - "Ontic's node lists one proxy, to http://127.0.0.1:4848, and no 4849; the OS and Clay serve status match the captures; GET /login answers 200 and the other four answer 404"
- id: ontic.access.scn.socket_origin_checked
  covers:
    - ontic.access.req.socket_origins
  given:
    - "the browser endpoint with the release's check_origin"
  when:
    - "a LiveView socket connects with `Origin: https://evil.example`, then with `Origin: http://127.0.0.1:4848`, then with `Origin: http://localhost:4848`, then with the tailnet URL from tailnet_url"
  then:
    - "the first is refused and the other three connect"
- id: ontic.access.scn.prod_refuses_other_roles
  covers:
    - ontic.access.req.prod_roles_only
  given:
    - "bin/ontic-db-setup has run on homebox's Postgres 17"
  when:
    - "the OS user runs `psql -d ontic_prod` over the socket and `psql -h 127.0.0.1 -d ontic_prod`, ontic_app connects to ontic_prod with the password from ~/.config/ontic/ and then with `wrong`, and the OS user runs `psql -d ontic_dev`"
  then:
    - "both OS-user connections to ontic_prod fail with `pg_hba.conf rejects connection`, ontic_app connects with its password and fails with `password authentication failed` for `wrong`, and the ontic_dev connection succeeds"
- id: ontic.access.scn.app_role_cannot_skip_triggers
  covers:
    - ontic.access.req.app_role_limited
  given:
    - "ontic_prod migrated by ontic_owner"
  when:
    - "ontic_app runs `SELECT rolsuper FROM pg_roles WHERE rolname = 'ontic_app'`, counts tables owned by ontic_app in pg_tables, runs `ALTER TABLE schema_migrations DISABLE TRIGGER ALL`, and runs `SET session_replication_role = replica`"
  then:
    - "rolsuper is false, the count is 0, the ALTER fails with `must be owner of table schema_migrations`, and the SET fails with permission denied"
- id: ontic.access.scn.db_setup_second_run_changes_nothing
  covers:
    - ontic.access.req.db_setup_idempotent
  given:
    - "bin/ontic-db-setup has run once, with pg_hba.conf and the two password files hashed"
  when:
    - "it runs a second time with its stdout and stderr captured"
  then:
    - "it exits 0, the three hashes are unchanged, the count of ontic_prod lines in pg_hba.conf is the same as after the first run, `stat -f %Lp` shows 600 for both password files, and neither password appears in the captured output"
- id: ontic.access.scn.boot_reads_files_not_op
  covers:
    - ontic.access.req.secrets_at_rest
  given:
    - "a tmp ~/.config/ontic holding secret_key_base, ops.key, the ontic_app password and tailnet_login, and a fake `op` on PATH that logs each call"
  when:
    - "the release boots, then boots again with secret_key_base removed"
  then:
    - "the first boot answers GET /healthz on 4849 with 200 and the fake op's log is empty; the second exits non-zero with a message naming secret_key_base, and its output holds none of the file values"
- id: ontic.access.scn.sign_out_ends_the_cookie
  covers:
    - ontic.access.req.sign_out
  given:
    - "the owner signed in with cookie c1"
  when:
    - "DELETE /logout is sent with c1, then GET / with c1"
  then:
    - "the session's token row is gone and GET / redirects to /login"
- id: ontic.access.scn.sign_in_page_states
  covers:
    - ontic.access.req.sign_in_states
  given:
    - "LoginLive mounted signed out, with owner owner@example.com"
  when:
    - "the form is submitted with an empty password, then with `wrong-password`"
  then:
    - "the page shows `#login-form` with the owner field read only and holding owner@example.com, the 60-day line, 'Enter your password.' after the first submit with no token created, and 'Wrong password. Check your password manager.' after the second"
```

- id: ontic.access.scn.tailnet_needs_opt_in
  covers:
    - ontic.access.req.tailnet_opt_in
  given:
    - "a host whose instance file sets tailnet_opt_in false, then one with no instance file"
  when:
    - "the owner runs bin/ontic-tailnet"
  then:
    - "it exits 1 saying the host has not opted in and to set tailnet_opt_in true, runs no tailscale or launchctl command, and writes no LaunchAgent or tailnet_url"
- id: ontic.access.scn.db_setup_prod_only
  covers:
    - ontic.access.req.db_setup_prod_only
  given:
    - "a scratch Postgres cluster with no Ontic database or role"
  when:
    - "bin/ontic-db-setup --prod-only runs against it"
  then:
    - "ontic_prod exists, owned by ontic_owner, ontic_owner and ontic_app sign in to it with their passwords, and the cluster has no ontic_dev or ontic_test database"
- id: ontic.access.scn.peer_keys_scoped
  covers:
    - ontic.access.req.peer_agent_acts
    - ontic.access.req.peer_bearer
    - ontic.access.req.browser_refuses_agent_paths
  given:
    - "peers/annex.key and peers/annex.agent_work.key in the config directory, the ops key, and the owner signed in"
  when:
    - "the browser endpoint gets GET /peer/v1/snapshot, and the agent endpoint gets each /peer/v1 route with no key, a wrong key, the ops key, the owner's cookie, the agent_work key and the operator key, each as x-ontic-peer annex"
  then:
    - "the browser endpoint answers 404, the first four get 401, the operator key reads the snapshot, the agent_work key gets 403 on each read that takes the operator scope only, such as the snapshot, and an agent route takes it where ontic.access.req.peer_agent_acts allows the call"
- id: ontic.access.scn.loopback_owner_claim_flow
  covers:
    - ontic.access.req.loopback_owner_claim
    - ontic.access.req.single_owner
  given:
    - "a fresh database with no owner and a single-use setup claim issued by Ontic.Accounts.issue_setup_claim/1"
  when:
    - "proxied or Tailscale-headed requests hit /setup, then two concurrent claims race on loopback with the printed code, then /setup is visited again"
  then:
    - "every proxied, non-loopback or Tailscale request gets 403 before any form renders, exactly one concurrent claim succeeds and consumes the claim, and subsequent GET and POST requests to /setup return 404"
```

```spec-verification
- id: ontic.access.vrf.tagged_tests
  kind: tagged_tests
  covers:
    - ontic.access.req.sqlite_no_owner
    - ontic.access.req.loopback_listeners
    - ontic.access.req.browser_refuses_agent_paths
    - ontic.access.req.credentials_stay_on_their_endpoint
    - ontic.access.req.ops_bearer
    - ontic.access.req.single_owner
    - ontic.access.req.loopback_owner_claim
    - ontic.access.req.claim_preset
    - ontic.access.req.password_sign_in
    - ontic.access.req.sixty_day_session
    - ontic.access.req.deep_link_returns
    - ontic.access.req.no_lockout
    - ontic.access.req.tailnet_login_required
    - ontic.access.req.forged_login_not_trusted
    - ontic.access.req.tailnet_node_serves_browser_only
    - ontic.access.req.tailnet_opt_in
    - ontic.access.req.db_setup_prod_only
    - ontic.access.req.socket_origins
    - ontic.access.req.prod_roles_only
    - ontic.access.req.app_role_limited
    - ontic.access.req.db_setup_idempotent
    - ontic.access.req.secrets_at_rest
    - ontic.access.req.sign_out
    - ontic.access.req.device_list
    - ontic.access.req.sign_in_states
    - ontic.access.req.peer_bearer
    - ontic.access.req.link_without_domain
    - ontic.access.req.one_domain_link
    - ontic.access.req.manages_machine
    - ontic.access.req.setup_page_there
    - ontic.access.req.setup_page_way
    - ontic.access.req.linked_socket
    - ontic.access.req.shared_project
    - ontic.access.req.peer_read_api
    - ontic.access.req.machine_names
    - ontic.access.req.peer_snapshot_rest
    - ontic.access.req.peer_catalog
    - ontic.access.req.peer_protocol_version
    - ontic.access.req.peer_build_and_flows
```
