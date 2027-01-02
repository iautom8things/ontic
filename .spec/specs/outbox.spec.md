# Outbox: drafts and sign-off through mcpd

An agent that wants to send a Slack reply, a Jira update or a note to Zuri
calls `outbox.draft`. Ontic screens the text, marks any finding on the draft
instead of refusing it, writes a durable draft hold and
a Sign-off pending item, and answers the agent at once, so the turn never
waits on the owner. `Ontic.Holds.Sender`, a Task.Supervisor child, submits each
legacy draft to mcpd as client ontic with a `_meta.ontic` block that names the hold,
the agent and the cited facts. It keeps at most 4 of Ontic's cards live, queues
the rest by age and turns mcpd's refusals into states instead of failures.
`Ontic.Mcpd.Poller` reads `GET /ontic/cards` every 5 seconds while mcpd answers, and each poll
replaces what Ontic knew. The owner decides in Ontic, in mcpd's inbox or in the
Slack DM. Ontic decides by hold ref with the digest of mcpd's own rendering,
and a production command also takes the typed short name. mcpd runs and audits
legacy writes. Local mounts use durable delivery intents. Ask and tool holds that wait 2 minutes, or that start
while no page is connected, get a `relay.ask` card, so mcpd and the Slack DM
can answer them too.

The spec says every report waits for their one-click sign-off in mcpd, that mcpd
is how they answer while away, and that approving a draft confirms the
unconfirmed facts it cites. mcpd's cards expire after about 30 minutes, mcpd
caps pending cards per client, a restart kills the call that holds a card, and
mcpd's digest covers fields only mcpd renders (04a T7, T13, T14, T15). So the
hold in Ontic never expires and the card is only its notifier. Boot reconciles
with mcpd's recorded outcome before anything else, so a restart never sends a
message twice. Ontic submits a second card for a hold only when they tap
Approve, so their Slack DM never repeats. Reading 2 decides which approvals
confirm cited facts: Ontic's sign-off, or mcpd's inbox with the draft
unchanged. A Slack DM approval, which never shows the facts, or an approval of
edited text sends the message and leaves the facts unreviewed, and the receipt
says so. Q2, answered yes in 07, keeps mcpd's typed short name. Since
2026-12-28 the owner types it only for a command on production.

Stage M changes mcpd (~/dev/home/mcpd, its own epic, shipped with mcpd-ship).
mcpd verifies Ontic's BEAM credential on MCP requests and shows `_meta.ontic` through the display-only `context` field,
adds `relay.ask` as a gated tool with no side effect on a mount fenced to
the ontic client, and serves `GET /ontic/cards` and
`POST /ontic/cards/decide` on loopback behind a bearer derived from
~/.config/mcpd/ontic.key (04c B3, D7). A decide for a card that does not exist
yet waits briefly for it, and mcpd's audit line records "decided via ontic,
session <id>". mcpd's Slack policy gets `one_tap` for the `jira` and
`relay` mounts at normal risk (04e M1, M2), and mcpd commits goldens for the
API, which Ontic pins by hash (04b T12). Stage B2 adds the
`Ontic.Mcpd.Client` behaviour and its HTTP implementation for read tools.
Stage D1 builds the outbox tools, the Sender, the poller, the relay and boot
reconcile. The gate's denial of direct mcpd writes belongs to C3, and the
sign-off objects on home and in threads belong to D2.

```spec-meta
id: ontic.outbox
kind: integration
status: draft
summary: "outbox.draft screens the text and shows a finding or a failed screen on the sign-off object instead of refusing, writes a draft hold and a Sign-off pending item, and answers the agent at once without blocking the turn. Holds.Sender submits each legacy draft to mcpd as client ontic with _meta.ontic, keeps at most 4 live cards, queues the rest by age and maps mcpd refusals to states. The poller reads GET /ontic/cards every 5 seconds while mcpd answers, backs off when it cannot reach mcpd, and reconciles signed session launches when needed. Ontic decides by hold key with the digest of mcpd's own rendering, and a production command takes the typed short name. At boot Ontic reconciles every live card with mcpd's outcome before anything else; it never resubmits on its own, only when they tap Approve on an expired or withdrawn card. An ask or tool hold unanswered for 2 minutes, or raised with no page connected, gets a relay.ask card. Approving in Ontic or in mcpd's inbox with the draft unchanged confirms the cited facts; a Slack DM approval or an edited draft sends and leaves them unreviewed, and the receipt says so. Local writes require a durable intent and a receipt."
surface:
  - lib/ontic/mcpd/sync.ex
  - lib/ontic/mcpd/poller.ex
  - lib/ontic/mcpd/client.ex
  - lib/ontic/mcpd/http.ex
  - lib/ontic/mcpd/cards.ex
  - lib/ontic/mcpd/keys.ex
  - lib/ontic/application.ex
  - lib/ontic/mcp/mounts.ex
  - lib/ontic/mcp/policy.ex
  - lib/ontic/mcp/transport.ex
  - lib/ontic/holds/hold.ex
  - lib/ontic/holds/delivery.ex
  - lib/ontic/holds/draft.ex
  - lib/ontic/holds/sender.ex
  - lib/ontic/holds/relay.ex
  - lib/ontic/tools/outbox.ex
decisions:
  - ontic.decision.local_delivery
  - ontic.decision.drafts_in_ontic
  - ontic.decision.fact_confirmation
  - ontic.decision.deny_and_hold
  - ontic.decision.ledger_transact
  - ontic.decision.one_tap_target
  - ontic.decision.domain_rule
  - ontic.decision.pointers_not_copies
  - ontic.decision.test_tiers
  - ontic.decision.friction_floor
```

```spec-requirements
- id: ontic.outbox.local_delivery
  priority: must
  statement: "Bind a draft to its backend at creation. Existing cards stay on mcpd. Local approval clears the pending item’s offers and commits one intent in the same transaction before sending. The whole HTTP exchange has a five-second deadline even if the recipient streams heartbeats. After a timeout or caller death, reconcile only by matching recipient receipts, at boot before polling or dispatch and until settled after pauses that grow with the age of the newest waiting intent, from one minute to ten. When boot recovery finds a receipt, link the sent draft to its project before background update checks or the browser endpoint start. Staging a candidate runs neither delivery recovery nor update checks. Use the tailnet HTTPS origin when available and otherwise build the hold link from the configured browser URL and listener. Never resend or fall back to another backend. Pending local drafts remain invisible to both queue and approval in the previous release. Ignore empty, oversized, invalid UTF-8 or NUL-containing receipts and continue recovery after a failed lookup."
- id: ontic.outbox.local_mounts
  priority: must
  statement: "A model sees and calls only explicitly granted reads on local stdio and loopback HTTP mounts. Only serve mounts in the profile domain on a host that serves that domain. Projectless local drafts use Work on a work-only host and Personal elsewhere. Deny unknown tools, writes and internal receipt lookups. Check the current host at binding, approval and recovery. Require an approved read for receipt lookup and reject known outbound tools there. Malformed mounts grant nothing. The registry, each mount, its read table and each input schema must be plain maps. Server and tool names must match in full, with no trailing newline. If Phoenix cannot encode a read schema as JSON, omit that read from discovery and refuse its calls while keeping healthy reads available. Ask a mount's server for protocol 2025-11-25, go on in the version it answers when that is one Ontic's own server speaks, and name it in each later HTTP request. An agent's read has 30 seconds for the whole exchange, in a process of its own, while listing a server's tools and delivering a draft keep 5. When a read fails, the agent gets the server's own error text, cut to 1,000 characters and marked as that server's words, or is told that the answer was over 1 MiB on stdio or came too late. That text enters no log. When a call is over, ran out of time or lost its caller, a stdio server has one second to leave, and one minute after a draft, which nothing sends again. Then TERM and one second later KILL end it, with the children in its process group and only while that group is still the one Ontic started. No caller waits for that. HTTP mounts require a valid loopback URL with an effective port from 1 through 65535. Stdio arguments must form a proper list of UTF-8 strings without NUL bytes. Every write name and any configured receipt name must be a nonblank UTF-8 string without NUL bytes. Before falling back to mcpd, validate the configured mount shape, transport, write list and any receipt name, even when the mount declares no writes. Stdio children receive a minimal environment and discard stderr. Closing the port drains outstanding messages."
- id: ontic.outbox.draft_screened_first
  priority: must
  statement: "`outbox.draft` passes the draft's body and every other text field it will store through `Ontic.Secrets` before it writes anything. Neither a finding nor a failed screen refuses the draft, and neither does a scan cut short twice, since the draft's change reason is Ontic's own words and skips the ledger's screen. A finding keeps the text as the agent wrote it, since the owner reads every draft before it goes, and records the field and the finding's rule on the hold; the sign-off object then reads \"Possible secret in <field>. Read it before you approve.\" above Approve, naming the field in words (the message, the recipient, the recipient's name, the thread link), and the card's `_meta.ontic` context carries the same sentence. A failed screen records the hold as unscreened and the object reads \"Not screened for secrets.\" The agent's answer names a flagged field without repeating its text."
- id: ontic.outbox.draft_answers_at_once
  priority: must
  statement: "A screened `outbox.draft` strips unresolved fact refs into warning notes instead of failing the draft, and writes, in one ledger change attributed to the calling agent's session and turn, one `holds` row of kind draft with a ref of the form h-<n>, the target, the mcpd tool, the payload, the resolved cited fact ids and the agent, session and project. When `Ontic.Autonomy.allows_outbox?/2` grants the target (and the screen gave a verdict and flagged no secret), the draft marks `auto_approved: true`, skips creating a blocking Sign-off pending item, and dispatches immediately via `Sender.dispatch_auto/1` with `_meta.ontic.auto`. Otherwise it opens one Sign-off pending item, keeps `tool_use_id` when matching the newest running call, and returns 'Drafted as h-<n>. It waits for the owner's sign-off.' without waiting on any mcpd call."
- id: ontic.outbox.withdraw_ends_draft
  priority: must
  statement: "`outbox.withdraw` on a pending draft hold that the calling agent raised sets the hold's status to withdrawn, settles its Sign-off item and ends its card, so no later poll lists a card for it and nothing is ever sent for it. An Approve on a withdrawn hold sends no request to mcpd. Withdrawing a hold that is already sent, denied or failed changes nothing and tells the agent the hold's state."
- id: ontic.outbox.card_carries_origin
  priority: must
  statement: "Every card the Sender submits is a `tools/call` to mcpd as client ontic (`X-Mcpd-Client: ontic`) carrying a `_meta.ontic` block with the hold's Sign-off item URL, the hold ref, the agent's name, the cited fact refs and the count of those still unreviewed, plus `auto` (from `Ontic.Autonomy.to_mcpd_grants/1`) and `project` on auto-approved drafts. A draft card calls the hold's mcpd tool with arguments built from its payload; a relay card calls `relay.ask`."
- id: ontic.outbox.jira_profile_work_only
  priority: must
  statement: "The Sender names the `ontic-work` profile on a submit only when the hold's project is in the work domain. A hold in a personal-domain project, or with no project, is never submitted under that profile."
- id: ontic.outbox.live_card_cap
  priority: must
  statement: "The Sender never submits a draft card or a relay card on its own while 25 (`Sender.cap()`) of Ontic's cards are live in mcpd, counting draft and relay cards together. A draft that finds no free slot reads card_state queued. When a slot frees, the waiting hold with the earliest inserted_at gets the next card."
- id: ontic.outbox.refusals_mapped
  priority: must
  statement: "When mcpd refuses a submit because it is draining, because Ontic's pending cap is reached, or because an identical card from Ontic is already waiting, the hold stays pending with no live card and records which of the three refusals it got, and the sign-off data Ontic offers carries a different line for each. A drain or cap refusal puts the hold back in the queue in its age order. A duplicate refusal leaves the hold out of the queue until they tap Approve, so mcpd never refuses it again on a loop. No refusal marks a hold failed or denied."
- id: ontic.outbox.sent_only_on_mcpd_result
  priority: must
  statement: "Sending a draft through mcpd records the receipt without creating an artifact or automatic identity links. A draft bound to mcpd reads sent only after mcpd's `tools/call` for it returns an approved result whose write ran, or after mcpd's recorded outcome at boot says the write ran. In that one ledger change the hold's result holds the final text from mcpd's '(Approved)' result, or 'Sent with your edits from mcpd.' when they edited it there and mcpd returned no final text, decided_via names where they approved as mcpd reports it (ontic, mcpd_inbox or slack), and the Sign-off item settles with a receipt that gives the time, where mcpd posted it and what happened to the cited facts. When mcpd reports that the approved write failed, the hold reads failed with one sentence that carries mcpd's error ('You approved it, but mcpd could not send it: <error>.'), its Sign-off item settles with that same sentence, and no cited fact changes its review state."
- id: ontic.outbox.confirmation_by_path
  priority: must
  statement: "A draft approval never confirms an agreement or grants authority to execute it. Sending a draft marks its cited facts confirmed, in the change that marks the hold sent, only when they approved through Ontic's sign-off or in mcpd's inbox and the final text mcpd reports equals the draft's text. An approval in the Slack DM, or of a final text that differs from the draft, sends the message, leaves every cited fact's review state as it was, and gives a receipt that says the cited facts stay unreviewed."
- id: ontic.outbox.deny_reaches_agent
  priority: must
  statement: "A deny in Ontic, in mcpd's inbox or in the Slack DM sets the draft hold denied with decided_via and the owner's note in one ledger change by the owner (actor `owner`, or `{owner, \"peer:<name>\"}` when they deny it from another machine), settles its Sign-off item, sends nothing and changes no cited fact. The drafting agent's session gets the message 'h-<n> denied: <note>' in its next turn. A drafting session that has ended continues first, in the same project thread when it ran in one, never in its PM's canonical chat. One that cannot start, as an archived thread's cannot, keeps the message in its inbox. A deny in Ontic needs no mcpd: when mcpd does not answer, the hold reads denied at once, its receipt says that mcpd closes the card once it is back, and the card stays live until the first poll that reaches mcpd rejects it. When mcpd's recorded outcome says then that the write ran before that deny, the hold reads sent and the session is told so."
- id: ontic.outbox.poller_full_resync
  priority: must
  statement: "`Ontic.Mcpd.Poller` calls `GET /ontic/cards` every 5 seconds while mcpd answers. While a poll fails, for whatever reason (mcpd is out of reach, refuses, or this machine has no key for it), the retry waits 5, 10, 20, then at most 30 seconds. A successful poll resets the interval and clears the retry time. A kick while failing or a manual Retry polls immediately with the interval reset. `next_retry_at/0` gives the scheduled retry time. After each successful poll, the mcpd cards Ontic offers are exactly that response's cards with mcpd's target, body, editor values, risk and digest, whatever earlier polls returned, so a card mcpd decided, expired or dropped in a restart stops showing at the next successful poll. A poll that changes the set broadcasts one message on `attention`, and a poll equal to the previous one broadcasts nothing. A failed poll keeps the last set and reports the mcpd source as failing."
- id: ontic.outbox.poller_holds_coalescing
  priority: must
  statement: "The poller runs the Sender queue once for holds ledger notices received in the 100 ms after the first notice. Every healthy poll runs Sender outcome reconciliation with the 30-second settle window, then ends settled cards and checks the queue for due relays, even when the card list is empty."
- id: ontic.outbox.session_reconcile
  priority: must
  statement: "On boot, after mcpd's boot id changes, after Recovery completes and after an unsuccessful session close, the poller posts the active Registry launches with Ontic's boot id and instance local to /ontic/sessions/reconcile. It takes snapshot_at in Unix seconds before reading the Registry. At boot the first attempt precedes Recovery relaunches. Recovery can proceed if mcpd is unavailable. The poller retries a failed reconcile on the next successful card read."
- id: ontic.outbox.decide_with_mcpd_digest
  priority: must
  statement: "Deciding from Ontic sends `POST /ontic/cards/decide` with the hold ref for a card Ontic raised, or the card id for a card another client raised, plus the decision, their user session as actor, and the digest that came with the mcpd rendering (target, body, editor values) that the sign-off showed them. Ontic never computes a digest from its own payload. When mcpd refuses the digest, nothing is sent, the hold stays pending, and the next poll's rendering replaces the old one for a fresh tap."
- id: ontic.outbox.high_risk_short_name
  priority: must
  statement: "mcpd wants the target's short name with every approve of a card it marks high risk. For a command on a production machine or database (`Ontic.Mcpd.Cards.typed_name/1`), Ontic sends no approve until they have typed it, and passes it to mcpd exactly as typed. For a draft, another client's card whose tool sends a message, reply, comment or mail, and a name nobody can type, one tap is enough: Ontic sends the short name of the rendering they saw, beside its digest. A merge, a deletion or a tool whose name does not tell is no message. The poller keeps that name on a draft's hold, so an expired draft takes one tap too. When mcpd refuses the name, the card stays pending and Ontic reports the refusal. A normal-risk card approves with one decide request and no name."
- id: ontic.outbox.boot_reconcile_first
  priority: must
  statement: "At boot, before the Sender submits any card, before any decide request and before the poller's first broadcast, Ontic asks mcpd for the recorded outcome of every hold whose card_state is live and settles each one: a write mcpd ran makes the hold sent, with the final text and fact confirmation an approved result would give; a denial makes it denied; a card mcpd withdrew when Ontic's call ended leaves the hold pending with card_state withdrawn. While mcpd cannot answer, Ontic submits and decides no mcpd cards."
- id: ontic.outbox.resubmit_only_on_tap
  priority: must
  statement: "Ontic submits at most one card per hold on its own. A pending hold whose card expired, or whose card mcpd withdrew, gets no new card from boot, a poll, the queue or a timer. Only their Approve on that hold in Ontic submits a fresh card, which Ontic then decides at once by hold ref with the digest of the rendering they last saw for the hold, which Ontic keeps on the hold from the last poll that listed its card, so the Slack DM never repeats a card they let expire."
- id: ontic.outbox.draft_revised
  priority: must
  statement: "`Ontic.Holds.Draft.revise/5` changes the text of a draft that waits, and sends nothing. The owner can change the message of a Slack draft or a Jira comment, the title and description of a Jira issue or update, and the comment of a Jira transition, and no other field. A draft approved by autonomy takes no change. Each change names the revision it was read at and adds one to `holds.revision`. A row of draft_revisions keeps each version with who made it and what the screen found, from the agent's own text as version 0, and Undo is a new version with an older text. The new text passes the same screen as the first, and its result replaces the old one. The text never changes while the draft can have a card in mcpd: Ontic withdraws a live card first, waits until its call ended, and keeps the text when mcpd does not confirm that. A tap whose call has not started by then sends no card. An mcpd whose card list names no `withdraw` decision refuses the change. An approval that got there first wins. After a change no card goes out by itself. Approve names the revision on the screen, and with another one nothing is sent, on mcpd and on a local mount. A changed draft gets its fresh card on that tap, and Ontic approves the card, by its id, only when its mount, its tool and each text the owner can change are the draft's own byte for byte. A card that differs is withdrawn. One that does not appear within 10 seconds waits for a tap of its own. An answer to a card with an earlier text settles nothing. While the text differs from the agent's, Approve confirms no cited fact and the button offers none. The agent hears of the change once, when the draft was sent: who made it, and the final text of each changed field, without a text that may hold a secret."
- id: ontic.outbox.relay_timing
  priority: must
  statement: "An ask or tool hold gets a `relay.ask` card once it has waited 2 minutes unanswered while an authenticated page is connected, or at once when it is raised while none is connected. It gets none before then and none after it is decided. Draft and field_change holds never get a relay card. Relay cards go to the oldest waiting holds first, within the 4-card limit, and each names the agent, the tool, an input summary, when the secret screen took a part out that this part still runs, and the hold's link in Ontic."
- id: ontic.outbox.relay_decides_hold
  priority: must
  statement: "An approve or deny on a relay card, in mcpd's inbox or in the Slack DM, decides its hold as the same answer on the page would, with decided_via set to where they answered. A relay card that expires leaves its hold pending and answerable on the page. When they decide the hold on the page first, Ontic ends its relay card, and the next poll lists no card for it."
- id: ontic.outbox.goldens_pinned
  priority: must
  statement: "test/fixtures/mcpd/ holds Ontic's copy of mcpd's goldens for the loopback API and signed MCP credentials (including mcpd_boot_id in the card response and the session close, reconcile and bad request responses) with a pinned sha256 for each file. CI tests of `Ontic.Mcpd.Client` and the poller replay these goldens through Req.Test stubs and open no connection to any mcpd. A test fails and names the file when a golden's hash differs from its pin."
- id: ontic.outbox.bearer_never_printed
  priority: must
  statement: "Ontic's requests to mcpd's `/ontic/*` routes carry a bearer derived from ~/.config/mcpd/ontic.key. The key and the bearer never appear in a log line, an error shown on a page or returned to an agent, a hold, a pending item or `/healthz`. A missing key file, or a bearer mcpd refuses, reports the mcpd source as failing with a message that names the key file and holds no key material."
- id: ontic.outbox.mcpd_auth_derivation
  priority: must
  statement: "Ontic derives the API bearer, Tier A BEAM credential and Tier B signing key from the trimmed ontic.key bytes with independent HMAC-SHA256 labels. The BEAM credential and signed launch token match mcpd's pinned ontic_auth.json. The application initializes the public key cache even with background work disabled. Cached entries refresh when the file's mtime, size or inode changes. Reads work directly from the file when the cache is unavailable."
```

```spec-scenarios
- id: ontic.outbox.scn.local_caller_dies
  covers:
    - ontic.outbox.local_delivery
  given:
    - "an approved local draft whose recipient accepted one delivery ID"
  when:
    - "the caller dies before recording the receipt and the delivery worker restarts"
  then:
    - "one receipt settles the draft and the recipient has accepted exactly one write"
- id: ontic.outbox.scn.local_reads_only
  covers:
    - ontic.outbox.local_mounts
  given:
    - "a local mount grants an agent one read and supports an outbound write"
  when:
    - "the model lists tools and calls both names"
  then:
    - "only the granted read appears and runs"
- id: ontic.outbox.scn.secret_in_body_flagged
  covers:
    - ontic.outbox.draft_screened_first
  given:
    - "a fake Ontic.Secrets that reports a finding for the marker SCREEN-ME, and a fake mcpd client that records every call"
  when:
    - "the Triage PM calls outbox.draft with kind slack_reply and the body 'Zuri, the key is SCREEN-ME'"
  then:
    - "the call returns the hold's ref and names the body as flagged without repeating it"
    - "the draft hold and its Sign-off pending item exist, the sign-off object reads \"Possible secret in the message. Read it before you approve.\", and the card the fake mcpd client received carries that sentence in its _meta.ontic context"
- id: ontic.outbox.scn.draft_returns_before_card
  covers:
    - ontic.outbox.draft_answers_at_once
  given:
    - "the Triage PM in session s-1, turn 4, on the work project Support triage"
    - "a fake mcpd client whose tools/call blocks until the test releases it"
  when:
    - "the PM calls outbox.draft with kind slack_reply, the #support-triage thread as target, the body 'Zuri, the poller fix ships Thursday.' and cites f-7k2q4mx and f-9m1x8rd"
  then:
    - "the call returns 'Drafted as h-31. It waits for the owner's sign-off.' while the fake tools/call is still blocked"
    - "one changes row, attributed to the PM's session s-1 and turn 4, holds hold h-31 with kind draft, status pending, card_state none, tool slack_post_message and both fact ids, and one Sign-off pending item for h-31"
- id: ontic.outbox.scn.withdraw_live_draft
  covers:
    - ontic.outbox.withdraw_ends_draft
  given:
    - "draft hold h-31 raised by the Triage PM, pending with card_state live, and a fake mcpd that lists its card c-1"
  when:
    - "the Triage PM calls outbox.withdraw for h-31, then the owner taps Approve on h-31"
  then:
    - "h-31 reads withdrawn and its Sign-off item is settled"
    - "the next poll lists no card tagged h-31, and the Approve sends no tools/call and no decide request"
- id: ontic.outbox.scn.withdraw_after_sent
  covers:
    - ontic.outbox.withdraw_ends_draft
  given:
    - "draft hold h-27 raised by the Triage PM, sent at 09:13"
  when:
    - "the Triage PM calls outbox.withdraw for h-27"
  then:
    - "h-27 still reads sent, no changes row is written, and the answer tells the agent h-27 was already sent"
- id: ontic.outbox.scn.card_shows_origin
  covers:
    - ontic.outbox.card_carries_origin
  given:
    - "an e2e release of Ontic and a scratch mcpd built from stage M's release on a free port, never 7425"
    - "a fake-harness Triage PM session and the facts f-7k2q4mx, unreviewed, and f-9m1x8rd, confirmed"
  when:
    - "the session calls outbox.draft for mcpd's selftest write, citing both facts"
  then:
    - "GET /ontic/cards on the scratch mcpd lists one card from client ontic whose context holds the item URL, hold h-1, agent Triage PM, both fact refs and an unconfirmed count of 1"
- id: ontic.outbox.scn.relay_card_calls_relay_ask
  covers:
    - ontic.outbox.card_carries_origin
  given:
    - "tool hold h-13 from the Triage PM for 'gh pr view 2141 --comments', and a fake mcpd client that records every call"
  when:
    - "the Sender submits h-13's relay card"
  then:
    - "the recorded call is tools/call relay.ask with X-Mcpd-Client ontic and a _meta.ontic block holding hold h-13 and agent Triage PM"
- id: ontic.outbox.scn.profile_follows_domain
  covers:
    - ontic.outbox.jira_profile_work_only
  given:
    - "draft hold h-40 in Support triage, a work-domain project, and draft hold h-41 in Agent environment, a personal-domain project"
    - "a fake mcpd client that records each call's headers"
  when:
    - "the Sender submits both"
  then:
    - "h-40's call names the ontic-work profile and h-41's call does not"
- id: ontic.outbox.scn.fifth_and_sixth_queue
  covers:
    - ontic.outbox.live_card_cap
  given:
    - "six pending draft holds h-1 to h-6, inserted one minute apart from 09:00, none with a card, and a fake mcpd client that accepts every submit"
  when:
    - "the Sender runs"
  then:
    - "h-1 to h-4 read card_state live, h-5 and h-6 read queued, and the fake recorded exactly four submits"
- id: ontic.outbox.scn.slot_goes_to_oldest
  covers:
    - ontic.outbox.live_card_cap
  given:
    - "h-1 to h-4 live, and h-5 and h-6 queued, with h-5 inserted at 09:04 and h-6 at 09:05"
  when:
    - "h-2's card expires"
  then:
    - "the Sender submits h-5 and h-6 stays queued"
- id: ontic.outbox.scn.three_refusals
  covers:
    - ontic.outbox.refusals_mapped
  given:
    - "a fake mcpd client that answers h-1's submit with mcpd's drain refusal, h-2's with the cap refusal and h-3's with the duplicate refusal"
  when:
    - "the Sender submits h-1, h-2 and h-3"
  then:
    - "all three holds read pending with no live card, each records its own refusal, and the sign-off data carries three different lines"
    - "h-1 and h-2 read card_state queued, h-3 stays out of the queue until they tap Approve, and no hold reads failed or denied"
- id: ontic.outbox.scn.drain_retried
  covers:
    - ontic.outbox.refusals_mapped
  given:
    - "h-1 queued after a drain refusal and two live cards"
  when:
    - "the fake mcpd client accepts submits again and the Sender runs"
  then:
    - "the Sender submits h-1 once and it reads card_state live"
- id: ontic.outbox.scn.approved_in_ontic_not_yet_sent
  covers:
    - ontic.outbox.sent_only_on_mcpd_result
  given:
    - "draft hold h-31 with a live card, and a fake mcpd client that accepts the decide but has not returned the tools/call"
  when:
    - "the owner taps Approve on h-31"
  then:
    - "h-31 does not read sent and its Sign-off item stays open"
- id: ontic.outbox.scn.write_failed
  covers:
    - ontic.outbox.sent_only_on_mcpd_result
  given:
    - "draft hold h-31 citing the unreviewed fact f-7k2q4mx, with a live card"
  when:
    - "the fake mcpd client returns an approved result whose write failed with 'channel_not_found'"
  then:
    - "h-31 reads failed with 'You approved it, but mcpd could not send it: channel_not_found.', and f-7k2q4mx still reads unreviewed"
- id: ontic.outbox.scn.inbox_approval_confirms
  covers:
    - ontic.outbox.sent_only_on_mcpd_result
    - ontic.outbox.confirmation_by_path
  given:
    - "draft hold h-31 with the body 'Zuri, the poller fix ships Thursday.', citing f-7k2q4mx and f-9m1x8rd, both unreviewed, with a live card"
  when:
    - "the fake mcpd client returns '(Approved)' with that same text, decided in mcpd's inbox at 09:13"
  then:
    - "one changes row sets h-31 to sent with decided_via mcpd_inbox and the final text in its result, marks both facts confirmed and settles the Sign-off item"
    - "the receipt names 09:13, the #support-triage thread and 2 cited facts now confirmed"
- id: ontic.outbox.scn.slack_dm_leaves_unreviewed
  covers:
    - ontic.outbox.confirmation_by_path
  given:
    - "the same draft hold h-31 with both facts unreviewed"
  when:
    - "mcpd's approved result says they approved in the Slack DM, with the text unchanged"
  then:
    - "h-31 reads sent with decided_via slack, both facts still read unreviewed, and the receipt says the 2 cited facts stay unreviewed"
- id: ontic.outbox.scn.edited_draft_leaves_unreviewed
  covers:
    - ontic.outbox.confirmation_by_path
  given:
    - "the same draft hold h-31 with both facts unreviewed"
  when:
    - "mcpd's approved result comes from the inbox with the final text 'Zuri, the poller fix ships Friday.'"
  then:
    - "h-31 reads sent with the Friday text in its result, both facts still read unreviewed, and the receipt says they stay unreviewed"
- id: ontic.outbox.scn.ontic_approval_end_to_end
  covers:
    - ontic.outbox.confirmation_by_path
    - ontic.outbox.decide_with_mcpd_digest
  given:
    - "an e2e release, a scratch mcpd on a free port and draft hold h-1 from a fake-harness PM session citing the unreviewed fact f-7k2q4mx, whose card the poll lists with its digest"
  when:
    - "the owner approves h-1's sign-off in Ontic"
  then:
    - "the decide request names hold h-1 with the digest from the poll, mcpd's selftest write runs, and mcpd's audit line reads decided via ontic with their session id"
    - "h-1 reads sent with decided_via ontic, and f-7k2q4mx reads confirmed"
- id: ontic.outbox.scn.deny_in_slack
  covers:
    - ontic.outbox.deny_reaches_agent
  given:
    - "draft hold h-30 from the Triage PM in session s-1, citing the unreviewed fact f-7k2q4mx, with a live card"
  when:
    - "mcpd's result reports a deny in the Slack DM with the note 'Wait for the release notes.'"
  then:
    - "h-30 reads denied with decided_via slack and that note, its Sign-off item is settled, nothing is sent and f-7k2q4mx still reads unreviewed"
    - "session s-1's next turn receives the message 'h-30 denied: Wait for the release notes.'"
- id: ontic.outbox.scn.poll_resync_after_restart
  covers:
    - ontic.outbox.poller_full_resync
  given:
    - "the poller's last poll, replayed from the goldens, returned card c-1 for hold h-31 and card c-2 from shell-mcp"
  when:
    - "the next poll fails with a connection refused error, and the one after returns only card c-3"
  then:
    - "after the failed poll Ontic still offers c-1 and c-2 and reports the mcpd source failing"
    - "after the next poll it offers only c-3 with mcpd's target, body, editor values, risk and digest, and one attention broadcast carries the change"
- id: ontic.outbox.scn.same_poll_no_broadcast
  covers:
    - ontic.outbox.poller_full_resync
  given:
    - "a process subscribed to attention and a fake mcpd that returns cards c-1 and c-2 on every poll"
  when:
    - "the poller's clock advances 15 seconds from its first poll"
  then:
    - "the fake received 4 GET /ontic/cards requests, 5 seconds apart, and the subscriber received one broadcast, from the first poll"
- id: ontic.outbox.scn.digest_mismatch_sends_nothing
  covers:
    - ontic.outbox.decide_with_mcpd_digest
  given:
    - "card c-1 for h-31 offered from the poll with digest sha256:aa11, and mcpd now holding c-1 with digest sha256:bb22 after an edit in its inbox"
  when:
    - "the owner taps Approve on h-31 in Ontic"
  then:
    - "the decide request carries hold h-31 and sha256:aa11, and mcpd refuses it"
    - "nothing is sent, h-31 stays pending, and after the next poll Ontic offers c-1 with sha256:bb22 and mcpd's edited body"
- id: ontic.outbox.scn.other_client_card_by_id
  covers:
    - ontic.outbox.decide_with_mcpd_digest
  given:
    - "card c-7 raised by sql-mcp at normal risk, offered from the poll with digest sha256:dd44"
  when:
    - "the owner taps Deny on c-7 in Ontic"
  then:
    - "the decide request carries card id c-7, decision deny, sha256:dd44 and their user session as actor, and no hold ref"
- id: ontic.outbox.scn.high_risk_needs_name
  covers:
    - ontic.outbox.high_risk_short_name
  given:
    - "card c-9 from shell-mcp at high risk on the target with short name annex-prod"
  when:
    - "the owner taps Approve with no name, then types annex-prod and taps Approve"
  then:
    - "the first tap sends no decide request and Ontic asks for the short name"
    - "the second sends one decide request carrying annex-prod"
- id: ontic.outbox.scn.wrong_name_refused
  covers:
    - ontic.outbox.high_risk_short_name
  given:
    - "the same high-risk card c-9"
  when:
    - "the owner types annex-stg and taps Approve"
  then:
    - "mcpd refuses the name, c-9 stays pending in the next poll, and Ontic reports the refusal"
- id: ontic.outbox.scn.normal_card_one_tap
  covers:
    - ontic.outbox.high_risk_short_name
  given:
    - "draft hold h-31 whose card c-1 mcpd marks normal risk"
  when:
    - "the owner taps Approve once"
  then:
    - "exactly one decide request goes to mcpd, with no short name"
- id: ontic.outbox.scn.boot_settles_sent_write
  covers:
    - ontic.outbox.boot_reconcile_first
  given:
    - "h-31 stored with card_state live, citing the unreviewed fact f-7k2q4mx, because Ontic died after mcpd ran an inbox approval of the unchanged text and before the result arrived"
    - "a fake mcpd client that records the order of every call"
  when:
    - "Ontic boots"
  then:
    - "the first mcpd call is the outcome lookup for h-31, before any submit, decide or attention broadcast"
    - "h-31 reads sent with the final text, f-7k2q4mx reads confirmed, and no card is submitted for h-31"
- id: ontic.outbox.scn.boot_withdrawn_waits
  covers:
    - ontic.outbox.boot_reconcile_first
  given:
    - "h-32 stored with card_state live, and mcpd's outcome for it 'withdrawn, the client went away'"
  when:
    - "Ontic boots"
  then:
    - "h-32 reads pending with card_state withdrawn, and no submit for h-32 follows"
- id: ontic.outbox.scn.boot_mcpd_unreachable
  covers:
    - ontic.outbox.boot_reconcile_first
  given:
    - "h-31 stored with card_state live, queued draft h-35, and a fake mcpd client that refuses connections"
  when:
    - "Ontic boots and 60 seconds pass on its clock"
  then:
    - "the fake recorded no submit and no decide request, and h-35 still reads queued"
- id: ontic.outbox.scn.expired_card_waits
  covers:
    - ontic.outbox.resubmit_only_on_tap
  given:
    - "draft hold h-27 whose card expired at 19:17 yesterday, with free card slots"
  when:
    - "Ontic restarts and its clock runs through 24 hours of polls and queue runs"
  then:
    - "the fake mcpd client recorded no submit for h-27 and h-27 still reads pending"
- id: ontic.outbox.scn.tap_resubmits_and_decides
  covers:
    - ontic.outbox.resubmit_only_on_tap
  given:
    - "draft hold h-27 whose card expired, last rendered for them with digest sha256:cc33"
  when:
    - "the owner taps Approve on h-27 in Ontic"
  then:
    - "the Sender submits exactly one fresh card tagged h-27, and Ontic sends a decide by hold h-27 with sha256:cc33 without a second tap"
    - "when mcpd's fresh card carries sha256:cc33, the write runs and h-27 reads sent"
- id: ontic.outbox.scn.relay_after_two_minutes
  covers:
    - ontic.outbox.relay_timing
  given:
    - "ask hold h-12 from the Triage PM for Bash, raised at 09:03:00 while an authenticated page is connected, and no live card"
  when:
    - "the relay check runs with now 09:04:59 and again with now 09:05:00"
  then:
    - "the first run submits nothing"
    - "the second submits one relay.ask card naming Triage PM, Bash, the input summary and h-12's link in Ontic"
- id: ontic.outbox.scn.relay_at_once_when_away
  covers:
    - ontic.outbox.relay_timing
  given:
    - "no authenticated page connected"
  when:
    - "the gate raises tool hold h-13 at 07:30:00"
  then:
    - "a relay.ask card for h-13 is submitted with now still 07:30:00"
- id: ontic.outbox.scn.no_relay_for_drafts
  covers:
    - ontic.outbox.relay_timing
  given:
    - "draft hold h-31 and field_change hold h-14, each pending for 10 minutes with no page connected"
  when:
    - "the relay check runs"
  then:
    - "no relay.ask card is submitted for either"
- id: ontic.outbox.scn.relay_oldest_first
  covers:
    - ontic.outbox.relay_timing
    - ontic.outbox.live_card_cap
  given:
    - "two of Ontic's cards live, and ask holds h-20, h-21 and h-22 raised at 09:00, 09:01 and 09:02 while a page is connected"
  when:
    - "the relay check runs with now 09:10"
  then:
    - "h-20 and h-21 get relay cards, h-22 gets none, and Ontic has 4 live cards"
- id: ontic.outbox.scn.relay_approved_in_slack
  covers:
    - ontic.outbox.relay_decides_hold
  given:
    - "tool hold h-13 with a live relay card"
  when:
    - "mcpd returns '(Approved)' for the relay call after a tap in the Slack DM"
  then:
    - "h-13 reads approved with decided_via slack and an unused one-time allowance, the same state Allow once on the page leaves"
- id: ontic.outbox.scn.relay_expired_still_waits
  covers:
    - ontic.outbox.relay_decides_hold
  given:
    - "tool hold h-13 with a live relay card"
  when:
    - "the relay card expires"
  then:
    - "h-13 stays pending and answerable on the page, and no second relay card is submitted"
- id: ontic.outbox.scn.page_answer_ends_relay
  covers:
    - ontic.outbox.relay_decides_hold
  given:
    - "tool hold h-13 with a live relay card c-5"
  when:
    - "the owner taps Deny on h-13 on the page"
  then:
    - "h-13 reads denied with decided_via ontic, and the next poll lists no card tagged h-13"
- id: ontic.outbox.scn.golden_drift_fails
  covers:
    - ontic.outbox.goldens_pinned
  given:
    - "test/fixtures/mcpd/cards_list.json with one byte changed from the copy whose hash is pinned"
  when:
    - "the golden pin test runs"
  then:
    - "it fails and names cards_list.json"
- id: ontic.outbox.scn.goldens_replayed
  covers:
    - ontic.outbox.goldens_pinned
  given:
    - "the pinned goldens and a Req.Test stub that replays the cards list response"
  when:
    - "Ontic.Mcpd.Client lists cards"
  then:
    - "it returns the golden's cards with their digests, and no socket opens to any port"
- id: ontic.outbox.scn.key_never_printed
  covers:
    - ontic.outbox.bearer_never_printed
  given:
    - "a test ontic.key in a tmp config dir holding TEST-ONTIC-KEY-0001, and a fake mcpd that answers 401 to every request"
  when:
    - "the poller polls and the owner approves card c-1"
  then:
    - "captured logs, the error offered to the page, the holds and pending_items rows and /healthz hold neither TEST-ONTIC-KEY-0001 nor the derived bearer"
    - "the mcpd source reads failing with a message that names ontic.key"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.outbox.draft_screened_first
    - ontic.outbox.draft_answers_at_once
    - ontic.outbox.withdraw_ends_draft
    - ontic.outbox.card_carries_origin
    - ontic.outbox.jira_profile_work_only
    - ontic.outbox.live_card_cap
    - ontic.outbox.refusals_mapped
    - ontic.outbox.sent_only_on_mcpd_result
    - ontic.outbox.confirmation_by_path
    - ontic.outbox.deny_reaches_agent
    - ontic.outbox.poller_full_resync
    - ontic.outbox.decide_with_mcpd_digest
    - ontic.outbox.high_risk_short_name
    - ontic.outbox.boot_reconcile_first
    - ontic.outbox.resubmit_only_on_tap
    - ontic.outbox.draft_revised
    - ontic.outbox.relay_timing
    - ontic.outbox.relay_decides_hold
    - ontic.outbox.goldens_pinned
    - ontic.outbox.bearer_never_printed
```
