# Ontology: facts with sources, history and conflicts

`Ontic.Ontology` holds what Ontic knows about the owner's work as linked facts. A fact is a statement in the Wikidata sense: a subject node, a predicate that names an approved link kind, and an object node or a value, each fact with its own sources, world time and review state. Several values may coexist. A replaced value stays visible as replaced, and a corrected value leaves agent reads for good. Projects, pending items, turn checks, the palette search and the project timeline read and write through these rules.

## Intent

The handover target is "each fact once with all its sources", and the owner has to trust what the triage PM cites. So an equal assert merges sources instead of adding a row, a disagreement becomes one conflict they can settle, and a correction keeps history without handing the old value back to an agent. `assert/2` takes a transaction-scoped advisory lock on (subject, predicate), which keeps those rules true while two backfill extractors and a live session write at once, with no EXCLUDE constraint. Refs carry a check character, so a mistyped citation cannot point at another real fact. The domain rule holds on reads as well as at launch: a session on a work profile never sees a personal row. The one-hop view stops at 12 entries, and there is no whole-graph view.

```spec-meta
id: ontic.ontology
kind: module
status: draft
summary: The ontology holds the 14 core kinds plus Slack channel and note, with predicates that must name an approved link kind; agents propose new kinds and link kinds and the owner approves them. assert/2 takes an advisory lock on (subject, predicate), adds sources to an equal current fact, and opens one conflict for a different single-valued value without replaces:; replacements land in world-time order, and each fact that stops standing records why (end_reason). correct/3 writes a confirmed row citing their correction, linked by corrected_from_id, and retires the old row with their name in history; retract/3 takes a value back and remembers it; merge_nodes/3 folds one node into another without rewriting a fact, and unmerge/2 reverses it. A source reads gone only after two definite not-founds a day apart. Refs are "f-" plus 6 characters plus a check character; nodes are unique per kind, domain and normalized name, resolve through their aliases, and close names of one domain join the near-match list until the owner merges them or says Keep separate. Agent reads never return retired rows, and a work-domain session never reads personal rows. Every artifact an Ontic-run agent makes becomes a node linked to its project, agent and conversation. neighbors/2 caps at 12 with the overflow folded, and reaches two hops only when asked. A fact derived from others reads needs_review once one of them stops standing, until the owner confirms it, and reads take as_of to answer as Ontic held the facts at a past time.
surface:
  - lib/ontic/repos/starter.ex
  - lib/ontic/ontology/merging.ex
  - lib/ontic/scribe.ex
  - lib/ontic/scribe/reader.ex
  - lib/ontic/scribe/event.ex
  - lib/ontic/scribe/proposal.ex
  - lib/ontic/jobs/scribe.ex
  - lib/ontic/ontology.ex
  - lib/ontic/memory.ex
  - lib/ontic/memory/compare.ex
  - lib/ontic/ontology/node.ex
  - lib/ontic/ontology/fact_source.ex
  - lib/ontic/ontology/impact.ex
  - lib/ontic/ontology/runtime_binding.ex
  - lib/ontic/ontology/resolver.ex
  - lib/ontic/projects.ex
  - lib/ontic/repos.ex
  - lib/ontic/pending.ex
  - lib/ontic/turns.ex
  - lib/ontic/turns/evidence.ex
  - lib/ontic/context/truth_set.ex
  - lib/ontic/search.ex
  - lib/ontic/search/postgres.ex
  - lib/ontic/search/sqlite.ex
  - lib/ontic/search/trigram.ex
  - lib/ontic/search/words.ex
  - lib/ontic/ontology/truth_snapshot.ex
  - lib/ontic/ontology/truth_import.ex
  - lib/ontic_web/live/project_live/truth.ex
  - lib/ontic/ontology/timeline.ex
  - lib/ontic/ontology/qualifiers.ex
  - lib/ontic/ontology/derivation.ex
  - lib/ontic/ontology/put_away.ex
  - lib/ontic/ontology/sync.ex
  - lib/ontic/ontology/sync/digests.ex
  - lib/ontic/ontology/sync/held.ex
  - lib/ontic/ontology/sync/intake.ex
  - lib/ontic/ontology/sync/landed.ex
  - lib/ontic/ontology/sync/merge.ex
  - lib/ontic/ontology/sync/receipt.ex
  - lib/ontic/ontology/sync/refused.ex
  - lib/ontic/ontology/sync/rows.ex
  - lib/ontic/ontology/sync/thing_merge.ex
  - lib/ontic/ontology/sync/things.ex
  - lib/ontic/ontology/sync/vocabulary.ex
  - lib/ontic/ontology/sync/waiting.ex
  - lib/ontic/ontology/impact_scan.ex
  - lib/ontic/ontology/truth_revision.ex
decisions:
  - ontic.decision.postgres
  - ontic.decision.ledger_transact
  - ontic.decision.facts_with_sources
  - ontic.decision.extractors_propose
  - ontic.decision.pointers_not_copies
  - ontic.decision.domain_rule
  - ontic.decision.fact_confirmation
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.ontology.req.runtime_impact
  priority: must
  statement: >-
    A confirmed owner agreement may contain one exact directive such as
    "deny profile claude/personal", "deny account codex/team", "deny model claude/opus"
    or "protect:lib". Account and profile name the same harness credential.
    A changed decision offers a read-only impact scan. It separates verified
    bindings, possible conflicts with file, line, paragraph and reason, and
    unchecked sources. Only a request searches documentation, specs, open
    tickets and project conversations. A match never directs a worker.
    Ordinary prose and agent decisions stay advisory. Ontic records the governing
    revisions for managed operations and premises. It checks fresh launches,
    queue promotion, resumes, watches, routines, approvals and patch publication
    against current rules. Preflight shares the resolver and its existing
    certification limits. These checks cannot constrain unrestricted shell access.
    Admission commits the session, bearer and governing revisions together.
    A side chat with no rules needs no revision row. A side chat is admitted like
    any other session, and Ontic rechecks each one before starting the harness.
    It checks live approvals before sending an answer and again when recording it.
    Agreement changes and a disabled profile compare old and new access. Only newly prohibited live workers get a durable explanation
    at a turn boundary. Restoring access before delivery cancels the explanation.
    Command wakes use the stored message ID for both enqueue and claim.
    Owner-only project autonomy updates (`Projects.update_autonomy/2,3`) commit
    through the ledger without altering node domain visibility.
- id: ontic.ontology.req.project_truth
  priority: must
  statement: >-
    A decision has at most one standing agreement. Node merges refuse two standing agreements. They preserve premises and respect retirements through inherited aliases. World-time ordering cannot revive a superseded agreement. Fact merges cannot combine agreements. Bulk confirmation skips agreements. An agent cannot restore a retired value without newer evidence. Only an owner action can change or retire it. Generic assertions and replacements cannot write that slot. Revisions keep the node, original evidence and ledger history. Agent choices remain advisory. An owner choice on the same topic supersedes an unreviewed inference, even if the wording matches. Undo restores that inference. A provisional choice stays quiet until a premise changes or a conflict needs review.
    Decisions groups authorized standing claims into Current and Needs attention.
    A changed premise explains why a plan needs review. History preserves past
    claims. Search narrows the selected list. Detail names the decision, project,
    dependents and evidence, with the one-hop graph folded. Legacy prose is
    advisory. The view also opens direct project links and compares facts recorded
    by the end of a UTC day with those standing now. A short deterministic
    brief uses up to three confirmed, current facts. The agent copy adds
    their citations. Truth Health links to today's review queues. Each
    snapshot reads the newest 50 visible facts. Comparisons distinguish
    review and status changes and ignore rows displaced by the limit.
    A plain historical view reads only the requested snapshot.
    Current rows and Truth Health flag missing evidence when at least one
    origin is visible and all visible origins are gone. Agent turns do not count.
    `project_truth/2`, `Resolver.agreements/1`, and `with_needs_review/1` compute
    `source_gone` and `needs_review` via batched `ANY($1)` or non-correlated joins
    without per-row correlated `EXISTS` scans.
    Work views require each visible citation to belong to a Work project.
    Sources without a project count as Personal, even on a Work fact.
- id: ontic.ontology.req.signed_truth
  priority: must
  statement: >-
    Peer snapshots sign the recipient, ordered revision and policy fingerprint.
    The receiver commits changes only after the publisher accepts the receipt.
    It applies the import once and undoes it, asks the publisher with no
    transaction open, then applies it again under the same checks. A stale
    answer or a stop before that commit leaves nothing. The publisher scans a
    snapshot before it stores or signs it, with no transaction open, and issues
    only the exact bytes it scanned. It refuses a project whose slug or domain
    changed since the caller authorized it.
    Repeating an accepted revision acknowledges it without reapplying it.
    Decisions reads grants, claims and policy in batches across peers.
    Import rejects stale or conflicting revisions under the import lock.
    An operator acknowledges only the exact current bytes for that peer and
    project. Offline or behind peers appear as pending on Decisions.
    A project exports signed JSONL only for confirmed, selected current claims
    whose complete premise chain may leave with them. Private claims and
    their dependents stay local. A failed secret scan blocks sharing.
    A file export atomically renames an exclusive temporary file in the same
    directory and removes the temporary file if the rename fails.
    Peers need an operator key, domain access and a project grant. A receiver
    asks nothing of a peer that may not call it (ontic.platform.peer_registry).
    Signing sorts nested object keys and unique withdrawal refs.
    Import verifies the pinned publisher key and scope before any writes.
    Import takes the shared owner lock before recording withdrawals or
    sources. It rejects a snapshot if the destination slug or domain has
    changed while it waited for the lock.
    Before starting the transaction, import screens both the signed bytes
    and all decoded strings, including nested keys and values. A finding or
    scanner failure rejects the snapshot.
    Under the assertion lock, a Work import rejects the snapshot if a merge,
    conflict or withdrawal would touch a fact hidden from Work. Before
    settling a withdrawal, it checks every standing fact with that subject
    and predicate. A refusal rolls back the source and receipt changes too.
    After rollback and upgrade, either a replay or a withdrawal can
    recover the receipt from the earliest citation by insertion time.
    A withdrawn source stays withdrawn on replay. The actor recorded by the ledger for the
    last retirement distinguishes a publisher withdrawal from a local
    retraction even if the receipt is gone.
    A withdrawal before the first import leaves a withdrawn source
    even without a citation, so rollback cannot revive that claim.
    The ledger identifies the snapshot citation that created a proposal.
    The last withdrawal retires an unreviewed imported proposal only
    when no live citation remains, regardless of publisher order.
    A local draft stays standing even if all its publishers withdraw.
    A matching import never adds premises to an existing claim.
    Publisher identities stay separate from same-name local people.
    New facts start unreviewed and disagreements open normal conflicts.
    A receipt prevents replay, even after a signed withdrawal. Withdrawal
    preserves independently supported and confirmed local facts. A publisher
    can withdraw only its own support. Unlike a local retraction, it never
    blocks another publisher or the owner from asserting that value later.
- id: ontic.ontology.req.turn_truth
  priority: must
  statement: >-
    At each ordinary turn Ontic pins authorized versions in the capped brief.
    Premise validity contributes to the digest. Open project receipts follow incoming links, settlement and premise withdrawal or restoration even when the citation label stays the same.
    Retained versions earn citation
    credit separately from this turn's brief and tool reads. A pending handshake earns no credit until the
    harness receives the prompt write. A switch across Claude, Codex and Antigravity
    preserves each unchanged claim digest even with no readable transcript.
    A resume sees corrections. A claim is called withdrawn only when it was retired
    or replaced, or the session may no longer read it, and never when it was put away. One that only lost its place in the brief, to newer
    claims or by its age, is not mentioned while it stays the same, and is sent again when it changes. Ontic records structured tool deliveries
    separately, including both hops of a neighbor lookup, and credits only
    delivered refs the answer cites. The thread
    counts distinct refs per delivery channel, separating retained facts
    from the fresh brief. Each visible ref belongs to either the cited
    or uncited context list. Each changed ref stays in its own group. Only facts visible to the session and current focus
    contribute to the counts, including changes to corrected claims.
    Written facts use that same check for their counts and links. A project-scoped reader also limits receipts and writes to authorized facts, including reachable projectless claims.
    A write detail requires visibility of every premise named by ref or ID.
    Fact changes reach the global fact topic so open receipts can follow
    corrections to projectless facts.
    Receipts track retracted pins within the active domain and focus for Undo
    while excluding them from all counts.
    Neither the digest nor the receipt records private reasoning.
    `Ontic.Turns.check/3` flags evals and ontology-query chat turns as uncited when served structured facts and citing none, while casual operational and worker turns with incidental refs are not flagged; `Ontic.Ontology.facts_for/2`, `project_truth/2`, `search/2`, and `Ontic.Ontology.Timeline.page/2` use indexed single-pass queries.
- id: ontic.ontology.req.source_read_compatibility
  priority: must
  statement: >-
    Source and candidate readers accept git_commit, git_blob, github_review,
    github_pull_request and truth_snapshot before writers do. Project rows,
    conflict cards and ontology.explain show them. The ontology and MCP
    tools refuse inline writes of these kinds or unknown kinds. Approved
    Scribe proposals may add all five kinds. Verified signed snapshot
    imports and withdrawals may also record truth_snapshot sources.
- id: ontic.ontology.req.scribe
  priority: must
  statement: >-
    Automatic PR reads retain the screened revision digest even without a matching line. Repeated automatic reads of that revision and digest create no ledger change, proposal or pending item. Only an explicit read opens review.
    Scribe screens Git, GitHub and snapshot evidence before proposing a project
    note. A worker PR on a confirmed repository queues a deterministic read.
    The job matches GitHub repository keys without regard to case at enqueue
    and execution. Both reads check the checkout identity and domain against
    the project. Before storing any excerpt, Scribe locks the project and
    rejects changes to the domain, repository or working directory.
    For automatic PR reads it also locks the original standing confirmation
    and repository node. A retracted link or a mismatched repository key or
    domain leaves no event, source, proposal or Home item.
    An unlinked local checkout must have no remote. GitHub owner checks use
    lowercase repository keys. Only the owner may request a restricted model
    to select a source line. Scribe skips the model when no screened line fits.
    Approval finishes external reads and screening before the transaction.
    It locks and rechecks both the open item and its project before writing.
    Replaying a source revision opens one Home item. Owner approval rereads
    the source and checks the revision, digest and excerpt. GitHub revisions
    use the pull request head SHA or the review commit ID. A missing or changed
    revision blocks approval even if the body is identical. Git blob digests
    include every committed byte, including trailing newlines. Approval writes a
    confirmed note with its anchor. Undo retires it and reopens the item.
    Neither a proposal nor these source kinds authorize agent replacement.
- id: ontic.ontology.req.starter_confirmation
  priority: must
  statement: "Only the explicit repo and board action confirms the repo belongs to the project, and makes the project's PM where one can run. Keeping or editing a suggestion confirms its decision with the repository, selected commit, file, line and original excerpt. Skipping and replaying a previous suggestion’s action write no decision."
- id: ontic.ontology.req.core_kinds_seeded
  priority: must
  statement: >-
    After the seeds run, the ontology holds an approved kind for each core kind
    the spec names: project, person, decision, artifact, conversation, meeting,
    Slack channel, Slack thread, note, ticket (bw or Jira), repo, pull request,
    agent and domain. Each seeded link kind is approved and records its from
    kinds, its to kinds and a cardinality of one or many. Running the seeds a
    second time adds no kind and no link kind.
- id: ontic.ontology.req.decision_records
  priority: must
  statement: >-
    A decision can say who decided, why and what it replaced. decided_by links
    it to each person who decided, because holds each reason as text, and
    supersedes links it to each earlier decision it replaces. Seeds add the
    three to an existing install the next time they run, which every release
    migration does. Agents record each one only when a source states it and
    leave out the rest. supersedes only records the link: the earlier decision
    keeps its facts and its state, and its row, its panel and its line in an
    agent's context say "superseded by" with the replacement's name while the
    link stands and the replacement has a claim of its own. A context block with no
    project names a replacement only when it reads that replacement's facts,
    which leaves out unreviewed ones dated over 30 days ago. A quiet
    provisional choice hides its own three until the decision has another
    claim or one of them needs review.
- id: ontic.ontology.req.predicate_is_approved_link_kind
  priority: must
  statement: >-
    A fact's predicate always names an approved link kind. An assert whose
    predicate is unknown or still proposed writes no fact, source or change, and
    returns a reason that names the predicate.
- id: ontic.ontology.req.agents_propose_owner_approves
  priority: must
  statement: >-
    An agent's propose_kind or propose_link_kind writes the new kind with status
    proposed and opens one proposal pending item. Only the owner can approve it, and
    an approval attempted by an agent actor is refused. No node or fact may use a
    proposed kind or link kind until the owner approves it.
- id: ontic.ontology.req.equal_fact_gains_sources
  priority: must
  statement: >-
    When a current fact already has the same subject, predicate and object,
    assert/2 adds only the sources that fact lacks and creates no second fact.
    Repeating an assert with a source the fact already cites adds nothing. Under
    N concurrent asserts of one triple, each citing a different source, every
    assert succeeds and exactly one current fact exists afterwards, citing all N
    sources.
- id: ontic.ontology.req.single_valued_disagreement_conflicts
  priority: must
  statement: >-
    When the predicate's link kind has cardinality one and the subject already
    has a current fact with a different value, an assert without replaces: keeps
    both facts readable, opens exactly one conflict that names the two facts, and
    opens one conflict pending item. Two concurrent asserts of different values
    for one subject and single-valued predicate leave exactly one open conflict.
    When several values already stand, kept side by side by Keep both or
    already in conflict, the assert opens one conflict and one item against
    each of them. For a link kind with cardinality many, different values stay
    current side by side and no conflict opens.
- id: ontic.ontology.req.replacements_follow_world_time
  priority: must
  statement: >-
    Replacements land in world-time order. replace/4 marks the old fact
    replaced, sets its valid_to to the new fact's valid_from and points it at the
    new fact, which becomes current, and the old fact stays readable as replaced.
    An old fact with no valid_from counts as older than the new value. A
    replace whose value the old fact already holds replaces nothing: the fact
    gains the evidence and the outcome is merged.
    When the backfill merge writes a value whose world time is earlier than the
    current value's, that value lands already replaced by the current fact, the
    current fact stays current, and no conflict opens. In the merge, only
    disagreeing values for the same world time open a conflict. An older
    value lands replaced by the earliest old value at or after its own
    valid_from, so valid_to is never before valid_from; the facts_valid_range
    check holds every new write to that. An older value equal to a standing
    one that starts later, with another value starting strictly between
    them, lands as its own replaced episode instead of adding sources to the
    later one.
    Given several standing facts of one subject and predicate, such as the
    values of a conflict, replace/5 replaces them all with one later value in
    one change: each reads replaced by the new fact, and their conflict
    settles with no conflict opened between a replaced value and the new
    one. A value older than any of them writes nothing and returns
    {:error, :not_later}.
- id: ontic.ontology.req.confirmed_fact_change_needs_evidence
  priority: must
  statement: >-
    An agent may replace a fact the owner confirmed or corrected only with new
    external evidence from Slack, Jira, a bw ticket, an upload or an artifact.
    An agent can cite a stored source_id or supply a non-empty inline locator.
    A stored archive_turn also qualifies. An inline archive_turn does not.
    Setting gone_at does not disqualify a stored source. Neither path accepts
    git_commit, git_blob, github_review, github_pull_request or truth_snapshot.
    Empty sources, harness_turn, manual, or a source
    the fact already cites (by source_id or by kind and locator) is no
    evidence. The backfill cites what Ontic itself read, so any source it
    gives counts. Without evidence, the replace writes nothing and returns
    {:error, :evidence_required}. With it, the new fact cites the evidence and
    is marked changed by an agent, and one agent_changed pending item per
    confirmed value it replaced offers Override. Override makes the owner's
    values current again: Ontic.Ontology.override/2 restores every fact the
    open agent_changed items on the changed fact name as previous_fact_id,
    whichever item the owner taps, never another fact the agent's change happens
    to have replaced, and settles those items. An open conflict on the
    changed fact resolves in the same change, and the fact it disagreed with
    reads replaced by the owner's value. Once
    the owner has confirmed or corrected the agent's fact, or no agent_changed
    item on it is open, Override returns {:error, :nothing_to_override} and
    writes nothing.
- id: ontic.ontology.req.correct_retires_and_keeps_sources
  priority: must
  statement: >-
    correct/3 writes a new confirmed fact holding the owner's value, with
    corrected_from_id naming the old fact (replaced_by_id keeps its timeline
    meaning), and the new fact cites one manual source, their correction, never
    the old fact's sources, which said the value they corrected away. When a
    standing fact already holds their value, it is confirmed, cites the manual
    source and names the old fact the same way. The old fact gets retired_at
    and review corrected, stays in the fact's history, and the change that
    retired it names the owner as its actor. An open agent_changed item on the
    old fact settles in the same change. Corrections racing on one fact
    retire it once. The eval grader follows corrected_from_id back through
    each correction, so an answer citing the corrected fact still counts the
    sources of the values it corrected.
- id: ontic.ontology.req.source_gone_only_on_not_found
  priority: must
  statement: >-
    Ontic.Ontology.source_gone/4 counts only a definite not-found from the
    origin (Ontic.Sources.Fetch answers {:error, {:not_found, text}} for
    Slack's channel_not_found, message_not_found and thread_not_found, Jira's
    missing issue and a missing file), read with the source's own domain's
    login. The first sets first_not_found_at; a second at least 24 hours
    later sets gone_at. A timeout, a connection error, an mcpd restart, an
    expired login or a read with the other domain's login leaves both unset.
    A later successful read (Ontic.Ontology.source_found/2) clears both. A
    gone source keeps every fact that cites it, and a fact reads with the
    source-gone mark only when it cites at least one visible origin and
    all visible origins are gone. The agent turn that wrote it does not count.
- id: ontic.ontology.req.sources_are_pointers
  priority: must
  statement: >-
    A source points at where its evidence lives and is stored once per kind and
    locator, however many facts cite it, so two facts citing the same Slack
    message share one sources row. The locator's key is canonical JSON, so two
    different locators never share a row. No stored excerpt is longer than 280
    characters.
- id: ontic.ontology.req.fact_refs_check_character
  priority: must
  statement: >-
    Text lookups accept a checked fact ref or a hyphenated UUID. They reject
    16-byte input even when it encodes an existing fact or node id.
    Every fact ref is "f-" followed by 6 characters and a check character
    computed from those 6, and no two facts share a ref. Changing any single
    character of a valid ref makes its check fail, so looking up a mistyped ref
    answers unknown fact and never returns another fact. When a newly drawn ref
    collides with an existing one, the insert retries with a fresh ref and
    succeeds.
- id: ontic.ontology.req.project_decision_writes
  priority: must
  statement: >-
    A project decision cannot change between a worker patch check and Git
    checkout. Creating or retiring a decision and adding, replacing or
    retracting its notes take a shared project lock until commit. This covers
    both the project on the decision and an explicit project on a note,
    including the first note that attaches a decision to a project. Retirement
    locks the note slot before reading attached projects. Creation rechecks
    the project domain under the shared owner lock and matches unique
    aliases in that domain. Project and fact locks use the same key for
    uppercase and lowercase spellings of each UUID. A domain change takes
    the exclusive owner lock before discovering attached projects and locks
    them before changing visibility. A writer attaching the first note holds
    the shared owner lock until commit. Both take owner locks before
    publication locks.
- id: ontic.ontology.req.nodes_unique_by_normalized_name
  priority: must
  statement: >-
    Decision names and aliases resolve only within the target project and domain when recording a decision.
    Nodes are unique per kind, domain and normalized name, with project as an additional key for decisions. Normalizing
    folds at least case and runs of whitespace. Every lookup of a node by kind
    and name goes through Ontic.Ontology.node_named/3, which looks in the
    given domain first and never raises on two rows. Creating a node that
    matches an existing node's kind and normalized name returns that node,
    also when two sessions create it at once, and so does a name that is an
    alias of exactly one standing node (nodes.alias_keys holds each alias
    normalized); an alias two nodes hold names neither. Creating a pull
    request by number alone names it owner/repo#number after its project's
    repository, and by a tracked repository's short name or GitHub URL after
    that repository, so the same number in two repositories is two nodes. A name close to an
    existing node's name by trigram similarity but not equal to it gets its
    own node, and the pair joins the near-match review list. Nothing merges
    nodes on similarity alone. The one-name-per-kind index of the release before
    ONT1 (nodes_kind_name_key) is dropped in ONT3, in a migration of its own
    marked as a delayed drop. Creating a node never returns the other domain's node: each domain has an
    entry of its own. Only a new project and a tracked repository's node take
    the other domain's standing node of that exact name when their own has
    none, under a transaction lock on kind and normalized name, so their
    adoption across domains works as it did with the index.
- id: ontic.ontology.req.personal_fact_own_entry
  priority: must
  statement: >-
    A fact a personal session asserts, or an artifact it links, without a project
    about an entry of the work domain stands on a personal entry of the same kind
    and name, created when there is none, whether the session gave a name or an id.
    A fact the owner adds without a project stands on an entry of the domain they
    chose. A work session that names somebody only the personal domain knows gets
    a work entry, and no answer says that a personal one exists. A personal
    session reads both entries. Facts that stood on a work entry before are not
    moved, and replacing a fact keeps its entry.
- id: ontic.ontology.req.undo_reverts_named_change
  priority: must
  statement: >-
    Ontic.Ontology.undo/2 reverts exactly the change it names, in one new
    change that names it: each fact, pending item and conflict that change
    updated goes back to its values before it, and each fact it inserted is
    retired. When a later change wrote one of those rows again, or cited a
    fact the named change inserted, undo answers {:error, :changed_since};
    when the named change wrote no fact, {:error, :nothing_to_undo}; when it
    is a node merge, {:error, :merge_change}, since unmerge/2 reverses those.
    Each refusal writes nothing, so an undo never takes back a later change's
    work.
- id: ontic.ontology.req.merge_nodes
  priority: must
  statement: >-
    Ontic.Ontology.merge_nodes/4 folds a loser node into a survivor in one
    change whose reason starts "Merged node". It refuses nodes of different
    kinds ({:error, :cross_kind}), of different domains
    ({:error, :cross_domain}), a node with itself and two nodes that each
    back a project. Under the advisory locks of every slot it touches, taken
    in sorted order, no fact changes its subject or object in place: each
    standing fact naming the loser reads replaced with end_reason merged and
    replaced_by_id pointing at the survivor's fact holding the same
    statement, which gains its sources, or at a new one, so a cited ref
    still leads to the value. A fact that would link the survivor to itself
    is retired. Each single-valued slot it touched is ordered by world time
    and values at its latest time open a conflict. The survivor takes the
    loser's name and aliases as aliases; the loser is retired with
    merged_into_id set; projects.node_id, projects.repo_node_id and
    accounts.node_id that named the loser name the survivor.
    Ontic.Ontology.unmerge/2, given the merge's change or the merged node,
    puts every row the merge updated back and retires each fact it inserted,
    in one change naming the merge, unless a later change built on it or a
    new thing has the old name.
- id: ontic.ontology.req.merge_review_list
  priority: must
  statement: >-
    The near-match review list (near_matches/1) pairs only standing nodes of
    one kind and one domain, and leaves out every pair the owner said is not the
    same and, before its limit applies, every pair whose ticket ids, pull request
    numbers or repositories differ. Ontic.Ontology.reject_merge/3 records that once per pair, lower id
    first, in the audited node_merge_rejections table; saying it again writes
    nothing. near_matches/1 reads from its scoped side (the project's nodes
    or the touched ids, else every standing node), finds each node's close
    names through the existing nodes_name_trgm index,
    reads each pair once as least and greatest id, so a rejection recorded
    for either order leaves the pair out, and returns at most 200 pairs
    unless its limit option names another number.
- id: ontic.ontology.req.merge_by_hand
  priority: must
  statement: >-
    Ontic.Ontology.Merging tells the owner before a merge what it does and writes nothing.
    candidates/2 gives things of the same kind and domain, by the words of a name or another name, or else the
    ones whose names look alike, and never a second project's own thing. order/3 lets a
    project's own thing stay, else the older one. preview/2 counts the facts that move, those
    the other one has too and the links between the two, and names the relations with one value
    where both have their own. merged_into/1 lists what was merged into a thing before.
- id: ontic.ontology.req.merge_facts
  priority: must
  statement: >-
    Ontic.Ontology.merge_facts/3 folds a standing fact into another standing
    fact of the same subject and predicate in one change: the survivor cites
    every source the loser cites, and the loser reads replaced by it with
    end_reason merged. Undo reverts it.
- id: ontic.ontology.req.retract
  priority: must
  statement: >-
    Ontic.Ontology.retract/3 is the owner's: the value was never true. One
    change retires the fact with end_reason retracted, settles the conflicts
    and agent_changed items naming it, and puts back what it replaced: the
    values a retracted standing fact replaced stand again (each one no other
    standing fact already holds), and the values a retracted history row
    superseded run on to what replaced it, never to an earlier end. A value that
    lost a conflict to that row, or that it overrode, keeps its own end or none.
    Two values standing again on a
    single-valued slot open one conflict. Agents stop reading the retracted
    fact, and Undo reverts the change.
- id: ontic.ontology.req.retraction_memory
  priority: must
  statement: >-
    A value the owner retracted on a subject and predicate stays retracted:
    assert/3, replace/5 and the backfill merge write no new fact holding the
    same object (by object_key) and answer {:error, :retracted}, unless a
    source they cite was observed after the retraction.
    Ontic.Ontology.retracted?/4 answers the same question.
- id: ontic.ontology.req.remember
  priority: must
  statement: >-
    Ontic.Ontology.remember/2 keeps one sentence in one change: a decision as the
    agreement of a decision node named by its first 100 characters, or by all of
    it when that name is taken, and a rule, a trap or a plain note as a note on
    the project's node, or without a project on one shared note of its own
    domain, never the other domain's. A rule and a trap
    carry it as the role qualifier and the reason as the note. The owner's
    sentence is confirmed, and an equal one an agent wrote becomes confirmed. An
    agent's decision is advisory, with the role delegated. A sentence may replace
    standing facts of any kind, which read superseded by it. An agent never
    replaces a fact the owner wrote, confirmed or corrected, nor one that waits
    for the owner's answer. One Undo brings back what was replaced. The answer to
    a decision card is kept with its question, unless the two are too long or
    hold a secret, and then the answer is kept alone.
- id: ontic.ontology.req.recall
  priority: must
  statement: >-
    Ontic.Memory.recall/2 answers a question with standing sentences the reader
    may see, best first: those of a project and those kept without one, or all of
    them. A word counts by how rare it is, more in the sentence than in a source
    or as a near spelling, and what the owner said or was kept on purpose comes
    before the rest. A name counts more than any ordinary word, and the sentences
    say what is one: a node goes by it, or most write it with a capital letter
    inside a line. The name of the project that is read counts for nothing. The
    first sentence for each rare word is always among those shown. The answer
    fits when one sentence holds at least 0.4 of the question by weight, filler
    words left out, and each id in the question is known. A word that no sentence
    holds counts too, and for a sentence that shares no name with the question it
    weighs as much as a name, so that one common word does not make a short
    question fit. Else it says that nothing fits and gives the two nearest
    at most. Each line reads alone and names its kind, reason, author,
    day, origin and ref. An answer from a card kept before answers held their
    question is found by it and read with it. Facts that were put away, replaced or taken back
    are left out.
- id: ontic.ontology.req.linked_recall
  priority: must
  statement: >-
    Ontic.Memory.Linked.answer/4 answers a linked machine's question about one
    project. It finds the project here by the repository key it is given
    (ontic.agents.project_repository), or by the slug when the project has no
    repository. Only an open project of the asked domain counts, and only when the
    link has that domain. Without a match it says so and searches nothing. It
    answers at most three sentences, only when they fit, each with its ref out of
    brackets and with the words Not confirmed when nobody confirmed it, and names
    the id of the fact behind each. It writes nothing, ends after one second and then says that it did not answer.
- id: ontic.ontology.req.fact_sync
  priority: must
  statement: >-
    Ontic.Ontology.Sync says which facts a project has, hands them out and takes
    them in, so that linked machines end with the same facts. A fact keeps its
    id and text, and its ref unless another fact has it there. A database trigger counts the changes to its life and to
    its review, whoever writes. The higher count wins, each for itself, and at a
    tie ended wins over standing and confirmed over unreviewed, so the result is
    the same in any order and when a row comes twice. One statement under two ids
    keeps the older one, and the newer ends as merged into it. When facts have each
    ended as merged into another of them, the newest stands again on every machine, so
    that a merge never takes a statement away everywhere. A thing that comes is one here
    when a thing of its kind and domain has its exact name, when somebody here merged one
    of that name into another, or when one here has another name of it that nothing else
    goes by on the machine it comes from. A name that came with a merge is no such name
    (ontic.ontology.req.merges_travel). A project's own thing is never found by such
    another name, and an older release names none. Two values that
    disagree open a conflict without an item, and an answer from another machine
    closes it. The fact a correction came from travels too, and one that lost it on the way
    gets it back in the next run.
    digests/2 and ids/3 compare a mark over the whole state and not
    the counts alone, since two machines that each changed a fact once have equal
    counts. A fact about a node of another domain, and one the secret scan stops,
    stays home and is counted. The rule that stopped a fact is kept with it, and one that was
    stopped before that is scanned once more. One whose statement stands there in another project
    is refused and touches nothing. A refused fact is not sent again for a day or
    until it changes. A fact brings the approved kinds and link kinds it needs.
    One whose key is unknown there is added as approved, without an item. One that
    is there stays as it is, and refuses the fact when it is only proposed. An import writes at most 100 facts in one
    transaction and leaves one receipt that names what was new, one history row
    for it, and history for the facts it changed. One that changes nothing leaves
    nothing.
- id: ontic.ontology.req.merges_travel
  priority: must
  statement: >-
    Ontic.Ontology.Sync.Things keeps for each project which of its things became part of
    another one, by kind and name, as a count: odd is merged, even is apart. merge_nodes/4 and
    unmerge/2 raise it, and merges from before this release count 1. Machines that share the
    project send each other all of these, and the higher count wins. At one count the project's
    own thing stays, else the one whose name comes first, and in a circle the first name stays
    and its own merge counts as undone. A project's own thing can have another name on each
    machine. A merge into it is in no circle, and where its name is the one that goes, both are one
    already, so that machine does nothing and passes the merge on with its count. A machine takes apart before the facts come and merges
    after them, by itself, without an item. The thing that goes is found among standing ones by its
    own name only. A project's own thing never ends by this, which is one line in the log
    without a name. When the thing that stays is not here, the merge waits for it, but not when it is
    the own thing of another project, since that can have a new name. A thing that goes and
    is not here leaves its name as another name on the one that stays, and takes it along again
    when the two are taken apart. A fact travels with the name it was written with, so it finds its own thing
    again on every machine. A take back retires no statement whose first fact does not stand
    again. A name with a secret stays home with its merge. Once two things are one, the
    old name leads to the one that stays and makes no second thing, but for a new project.
- id: ontic.ontology.req.recall_beside
  priority: must
  statement: >-
    When recall is about one project, Ontic.Memory.Linked.beside/5 asks each linked
    machine that has the project's domain, while this machine searches. It asks only
    when the agent reads that domain, never for an eval, and sends the question with
    the repository key, or the slug of a project without a repository. The search
    here is never cut short, and nobody waits for a machine longer than a second from
    the start. Each machine that has something gets a block of its own, at most three
    sentences. A sentence whose fact this machine holds in the project is left out,
    also when it ended here or was merged into another, and a machine that has nothing
    else gets no block. An answer that names no facts, from an older Ontic, is told whole. One sentence names each machine that is offline, late, refused or too
    old. Without a linked machine the answer is the one of this machine alone.
- id: ontic.ontology.req.compare
  priority: must
  statement: >-
    Ontic.Memory.Compare.print/3 takes a project, or none, and a question and
    prints the start list and the answer an agent gets the old way (by date, and
    ontology.search) and the new way (in order, and recall), each with its tokens.
    It reads only, and records nothing as looked up. In an installed build,
    Ontic.Release.compare_memory/2 opens the store by itself, prints it for one or
    more questions, and has the database refuse writes.
- id: ontic.ontology.req.put_away
  priority: must
  statement: >-
    Ontic.Ontology.put_away/3 is the owner's. For one project and a list of
    subject kinds it counts, by kind and with up to twenty examples, the
    standing facts that a background reader or Ontic itself wrote, that no
    person or agent wrote or cited a source on, that no tool gave to a session
    other than a background reader's, that are unreviewed and wait for no
    answer, and that no confirmed fact was derived from, directly or through
    others. It says how many facts of those kinds stay and why, and writes
    nothing. With apply: true it retires them with end_reason put_away in one
    change, set by statement and not row by row, so ten thousand facts hold
    SQLite's writer for well under a second. Facts about decisions, people,
    projects, repos, notes and domains never go. Agents stop reading a fact
    put away, and no turn calls it withdrawn. A fact derived from it does not
    read needs_review for that. Undo brings all of them back in one change,
    except one whose statement, or whose single value, stands again by then.
- id: ontic.ontology.req.put_away_stays_away
  priority: must
  statement: >-
    While a fact of a subject and predicate is put away, no write that nobody
    asked for adds one there: assert/3 and replace/5 answer
    {:error, :put_away} to a backfill run, to Ontic itself and to the artifact
    links of a turn's end, however new the source is. A person, an agent's own
    write and another publisher's signed claim may. Undo lifts it.
- id: ontic.ontology.req.end_reason_recorded
  priority: must
  statement: >-
    Every fact that stops standing records why in end_reason: superseded by a
    later value, conflict_lost when a conflict kept another value or a
    correction won, overridden, combined, retracted, merged or put_away. Undo puts the
    old end_reason back. The world-time timeline (order!/4) reads only
    superseded facts as ended at a time; a replaced fact with no end_reason
    and no valid_to is a conflict loser written before end_reason existed,
    and the ontology_invariants migration recorded those as conflict_lost.
- id: ontic.ontology.req.agent_reads_skip_retired
  priority: must
  statement: >-
    No agent read (search, get, neighbors, facts and explain) returns a retired
    fact, a retired node, or a value that only a retired row holds.
    Node changes also reach readers of linked people without a project through nodes:global. Attaching evidence to a projectless fact reaches fact_sources:global even when only the source association changes.
- id: ontic.ontology.req.work_sessions_never_read_personal
  priority: must
  statement: >-
    A work session may read nodes and facts of its own owner-approved personal project when every personal endpoint belongs to that project. Otherwise a work read never returns a node,
    fact, source or neighbor in the personal domain: no personal node, no fact
    whose subject, object or project is personal, and no source of a personal
    project, its own personal project aside. A session on a personal profile and
    the chief of staff on any profile read both domains. A read that names no session view answers as a
    work-domain session. Fact searches match regardless of letter case and apply
    the same domain restrictions to every match. explain shows an open conflict only when the reader
    can see the other fact too.
- id: ontic.ontology.req.changes_record_actor
  priority: must
  statement: >-
    Every ontology write (assert, replace, correct, confirm, override,
    resolve_conflict, combine, source_gone, and approving a kind or link kind) commits
    with a change record that names its actor and time. An agent's write names
    the agent, its session and its turn, and a fact an agent's assert creates
    cites that turn as a harness_turn source. An assert that lands on an equal
    fact adds only the sources it names.
- id: ontic.ontology.req.artifacts_linked_at_turn_end
  priority: must
  statement: >-
    At the end of each turn of a session Ontic runs, on any harness, every tool
    call that made an artifact (a claude.ai Artifact publish, an Exoterm artifact
    publish, a Codex Site, a shown widget or chart, a write of an .html file or a
    write of a vault field note, each as ontic.artifacts.capture reads it) becomes
    an artifact node linked to the session's project, its agent and its
    conversation, and the turn's report lists it. This holds when the agent never
    calls link_artifact. An artifact written or published again, or one the
    agent already linked, keeps a single node: the turn check and link_artifact
    both keep an artifact's path and its URL, whichever it has, and find its
    node by either one, so a publish with both a path and a URL, or a
    claude.ai Artifact publish known only by its URL, has one node. The node's
    props keep what the artifact is, the turn that last made it and the one that
    first did (ontic.artifacts.linked_facts). create_node stores where a new
    artifact lives, its content type and its time when the caller names none
    (ontic.artifacts.backfill). An Exoterm
    publish answers with the artifact as JSON, its URL relative to Exoterm's
    host: the check reads that answer from the call's raw output, keeps the
    URL made absolute on Exoterm's host, and names the node by the artifact's
    title. The links are facts (belongs_to the project's node, made_by the
    agent's node, made_in the session's conversation node) citing the turn.
- id: ontic.ontology.req.projects_have_nodes
  priority: must
  statement: >-
    Project tools resolve a hyphenated UUID by id and every other key by
    slug, including a 16-byte slug. Both lookups use the caller's scope.
    Every project has a node of kind project. Creating a project adopts a
    matching node when no other project owns it, even when the node is filed
    under another project. Its name and domain follow the new project and
    existing facts keep their links to it. A name another project's node holds
    is refused as a changeset error on creation or rename. A project an agent
    creates starts personal and opens one report pending item that names it.
    An agent cannot create a personal project by adopting a work node.
    Ontic.Projects.get_by_slug/2 reads a project by its short name under the
    same scope as every other project read.
- id: ontic.ontology.req.repo_node_reconciled
  priority: must
  statement: >-
    Ontic.Repos.ensure_project/3 tracks a repo from the catalog as a project
    in one change, under a transaction lock on the repo key, so concurrent
    calls make one project and a repeat call writes nothing. It adopts a
    project whose working folder is the checkout only when that project's
    domain is the repo's, and otherwise answers a domain mismatch. A new
    project is an unpinned unit in the repo's domain, named for the
    checkout's folder, or for the repo key when that name is taken or its
    unowned project node is in the other domain, which it never widens. The
    project points at one repo node in its own domain, matched by repo key,
    then path, then folder name where the node's repo key and path agree. It
    adopts an unowned node and writes the catalog's repo key and path over
    the node's, leaves a node another project owns with that project (so
    that project keeps its folder on /files), makes a node when none
    matches, and writes no fact. Every read of a project's facts (Overview,
    the timeline, the context brief, the since list and status.project)
    takes the facts it holds and those whose subject or object is its node
    or its repo node, and Overview files each under the node that is
    neither. ontology.assert naming a repo by its repo key or path reuses
    the repo node the session can see.
- id: ontic.ontology.req.pending_items_never_expire
  priority: must
  statement: >-
    Conflict, proposal and agent_changed pending items stay open until the owner
    acts on them, however old they get, and no job or timer settles them.
    Resolving the conflict, approving the proposal, or confirming or overriding
    the change settles the item and records the change that settled it.
    Only the owner can restore a change. A hold leaves the item
    open. On starter hosts the item also stays open until the owner confirms a
    restore of a Codex version from Ask to Run free. Keep and Restore lock the item
    before changing it. The first decision to commit keeps its receipt.
    Later decisions return settled without writing a change, even if they
    read the item before the winner committed. A separate agent edit leaves
    the item open and Restore returns stale with the current version.
- id: ontic.ontology.req.neighbors_capped_at_twelve
  priority: must
  statement: >-
    neighbors/2 returns only a node's direct links, never anything two hops
    away unless asked for depth 2 (ontic.ontology.req.neighbors_two_hops),
    and at most 12 entries unless its limit option names another cap
    up to 500. When a node has more than 12 direct links, whole kinds fold
    into one count entry each, largest kind first, until the entries fit in
    12. The items shown plus the folded counts always equal the
    node's number of direct links.
    Returned links retain their recorded order across kinds, with the fact
    ref breaking ties. The database returns at most 12 rows per visible
    kind and its full count.
- id: ontic.ontology.req.search_whole_words
  priority: must
  statement: >-
    Ontic.Search.search/2 returns matches grouped as threads, projects, agents,
    facts, sessions, tickets and the linked machines' names, and with `:only`
    reads just the groups it names. A row matches when each word of the query is
    a word of its texts or the start of one, in any order (Ontic.Search.Words).
    Nothing matches inside a word or by likeness, so a query with a word nobody
    used finds nothing, and neither does one with a slip in it. A word is a run
    of letters and digits, so the parts of an id, a ticket ref, a branch and a
    file path are words, and marks inside a query's word stand for any marks.
    The words may stand in different texts of one row, such as a thread's title
    and its project's name, or a fact's value and the name of its subject. The
    exact name comes first, then rows whose own text holds the words whole, then
    those where one only starts a word, then what matched by other text, the
    newest first in each, and the limit cuts after that. The searches of
    messages and of a linked machine's snapshot, and the browser's own filters
    (assets/js/search_words.js), go by the same rule.
- id: ontic.ontology.req.search_matches_near_spellings
  priority: must
  statement: >-
    Ontic.Ontology.search/2 also matches near spellings by trigram word
    similarity at 0.6, so an agent's query with a slip still finds the node or
    the value it names. A SQLite build has no pg_trgm, so Ontic.Search.Trigram
    gives the same scores there, for this search, near matches at 0.3 and the
    duplicate audit. A Postgres database with the C locale splits words at an
    accented letter and scores those apart.
- id: ontic.ontology.req.search_any_text
  priority: must
  statement: >-
    Any text is safe to search for. Quotes, stars, colons, brackets and words
    such as NEAR, AND and OR are looked for as they are and never read as search
    syntax or as a pattern, and none raises. Words of any script find their rows,
    also those with marks inside that SQLite splits them at. A blank text finds
    nothing in the palette, and a text of marks alone finds what holds them.
    SQLite takes a hyphen or a slash as the end of a word where Postgres also
    reads the whole as one, so a search there can count more matches, and on
    Postgres the palette finds a path in an excerpt, a description or an alias
    only by its first part or typed whole.
- id: ontic.ontology.req.search_short_text
  priority: must
  statement: >-
    In Ontic.Ontology.search/2 a text of one or two letters finds the names and
    values that hold it, words that start with it first. In the palette it finds
    only the words that start with it. Letter case does not count and accents do. The text
    searched folds its letters outside ASCII too, except on a Postgres database
    with the C locale.
- id: ontic.ontology.req.search_projects_by_repo
  priority: must
  stability: evolving
  statement: >-
    The projects group of Ontic.Search.search/2 matches a project by its name,
    slug, repo key, description and the last folder of its working folder.
    Projects rank by name (ontic.ontology.req.search_whole_words), then a pinned project ahead of an unpinned one, then the
    newer project first, so a pinned initiative outranks a repo project that
    matches as well.
- id: ontic.ontology.req.search_unopened_repos
  priority: must
  stability: evolving
  statement: >-
    Ontic.Search.search/2 also returns a repos group: the local repos in the
    Ontic.Repos.Catalog snapshot whose folder name or repo key matches and
    that no project tracks by repo key. It scores them in memory, reading no
    file: an exact folder name or repo key first, then as names rank
    (ontic.ontology.req.search_whole_words), and within a tier the most recent activity first. It asks the
    database which repo keys are tracked only when a repo matches.
- id: ontic.ontology.req.timeline_newest_first
  priority: must
  statement: >-
    The timeline resolves agent names by slug or UUID and normalizes UUID
    case for both the query and the lookup.
    Ontic.Ontology.Timeline lists one project's decisions and fact changes
    newest first, with a break at each change of month and a you-were-here
    marker at the latest stored session visit for that project, if one exists.
    Decision entries use the decision's effective date, and fact changes use
    the time of the recorded change. Undoing a correction shows the restored
    fact at the time of Undo. Confirm and Undo entries carry the action and
    the ledger change and its actor. The Timeline read resolves all agent
    actors together so reading a displayed entry takes no further queries.
    A project's fact changes are those of the facts it holds and of the facts
    whose subject or object is its node or its repo node.
    Every entry above the marker is
    newer than that visit, every entry below it is older, and no entry from
    another project appears.
- id: ontic.ontology.req.conflicts_name_standing_facts
  priority: must
  statement: >-
    After every write, each fact with status conflict is named by an open
    conflict, each open conflict names two facts that stand (not retired, not
    replaced) and has exactly one open conflict pending item, and a standing
    fact named by an open conflict reads conflict. A write that replaces or
    retires a fact in an open conflict, from an assert with replaces:, the
    backfill merge, a resolution, a correction or an Undo, settles that
    conflict and its item in the same change, with a receipt naming what
    replaced or retired the fact. When the conflict's other fact still stands
    and differs from the fact that replaced the gone one, one conflict and one
    item open between those two, unless an open conflict already names them
    or the owner kept both of them. Correcting a fact in an open conflict keeps
    the corrected value: each fact it was in conflict with reads replaced by
    the corrected fact, and Undo on the correction opens the conflict and its
    item again. Undo closes each conflict the undone change opened, with its
    item.
- id: ontic.ontology.req.combine_conflict
  priority: must
  statement: >-
    combine/3 is the owner's Combine on an open conflict. In one change it
    writes one confirmed fact for the conflict's subject and predicate
    holding their text, citing every source either side cites, each once,
    with valid_from the later of the two sides'. Both sides read replaced by
    it, the conflict reads resolved with resolution combined, and its
    pending item settles with a receipt. When a standing fact of the slot
    already holds the text, that fact is kept, confirmed, and gains the
    sources. The sides keep no valid_to, as a conflict's loser does, so a
    later backfill merge on the slot leaves them replaced and the combined
    fact standing. Undo on that change retires the combined fact, both sides
    stand in conflict again, and the conflict and its item reopen. An
    agent's combine is refused, blank text writes nothing, and combining a
    conflict that is no longer open answers {:error, :resolved}.
- id: ontic.ontology.req.kind_approval_undo
  priority: must
  statement: >-
    Ontic.Ontology.undo/2 on the change that approved a kind or link kind
    proposal puts the kind or link kind back to proposed and reopens its
    proposal item, in one change that names the undone one, so nothing can
    use it until the owner approves it again. Once a standing node uses the kind,
    or a standing fact the link kind, the undo answers {:error,
    :changed_since} and writes nothing.
- id: ontic.ontology.req.agents_apart_from_people
  priority: must
  statement: "The seeded agent kind has family agents and an untinted rounded-square glyph. The person kind keeps family people. A migration moves the existing agent kind in a ledgered change and reverses it in a change of its own."
- id: ontic.ontology.req.link_kinds_check_kinds
  priority: must
  statement: "An assertion checks its resolved subject kind against the approved link's from_kinds before checking its object node kind against to_kinds. An empty list allows any kind. An assertion outside those kinds returns the link key, side, attempted kind and allowed kinds, with no fact, source, fact source or change written. The assertion tool checks planned kinds before it writes either node and names the allowed kinds in its refusal."
- id: ontic.ontology.req.typed_values
  priority: must
  statement: >-
    A link kind that holds a value has a value_type: text (the default,
    which takes any value), date, datetime, number, boolean, or enum with
    its allowed_values. Every value written through assert, replace,
    correct, combine or the backfill merge passes one check: a date or
    datetime is stored as its ISO 8601 text, a number or a boolean as
    itself, from text too, and an enum value as the allowed value it names,
    matched like a node name. A value that does not fit answers
    {:error, {:value_type, key, type, value}} or
    {:error, {:value_not_allowed, key, value, allowed}} and writes nothing.
    Only Ontic sets value_type, allowed_values, acyclic and irreflexive:
    propose_link_kind ignores them. status stays text.
- id: ontic.ontology.req.links_never_loop
  priority: must
  statement: >-
    A link kind marked irreflexive refuses a link from a node to itself with
    {:error, :irreflexive}, and one marked acyclic refuses a link whose
    object already reaches its subject over the kind's standing links with
    {:error, :cycle}. Either refusal writes nothing. The check runs wherever
    a link starts to stand: a new fact, and a fact that stands again through
    Undo, Unmerge, Retract or Override. The acyclic check first takes a lock
    on the predicate, so links A to B and B to A written at once never both
    land. A node merge never refuses a link: a loop it closes opens one
    report item naming the links on it. The seeded blocked_by, part_of
    and supersedes are acyclic and irreflexive. A ledgered migration sets that
    on the blocked_by and part_of rows that predate it and opens a report item for a loop the data already held instead of
    failing.
- id: ontic.ontology.req.search_whole_graph
  priority: must
  statement: >-
    search/2 matches nodes by name and aliases, and facts by value, by the
    names of the nodes they link and by the excerpts they cite, by whole
    words and by near spellings of names and values. A Work session matches
    excerpts only from sources that belong to a Work project. It reads
    indexes over each table's own columns and writes no search column onto
    facts, so renaming a node rewrites no audited fact row. It leaves out
    replaced and retired facts unless include_history, status or valid_at
    asks for them. It filters by kind, domain and project_id, and for facts
    by predicate, status and subject, which leave nodes empty. A blank query
    with filters lists by the filters alone. It returns at most limit (20,
    at most 500) nodes and facts, with subject and object loaded, and how
    many more matched. The ontology.search tool takes the same filters and
    says how many more matched.
- id: ontic.ontology.req.world_time_snapshots
  priority: must
  statement: >-
    With valid_at, search/2, facts_for/2 and neighbors/2 return the facts
    true in the world at that time: not retired, standing or ended as
    superseded, with valid_from unset or at or before it and valid_to unset
    or after it. A fact that lost a conflict, or was retracted, overridden,
    combined or merged, records a change of belief and appears in no
    snapshot. The ontology tools take valid_at as ISO 8601.
- id: ontic.ontology.req.neighbors_filters
  priority: must
  statement: >-
    neighbors/2 and the ontology.neighbors tool narrow a node's links by
    predicate, the other node's kind, direction (out, in or both) and
    valid_at, add replaced links with include_history, and take limit as
    the entry cap. Folding counts only the links the filters keep.
- id: ontic.ontology.req.statement_qualifiers
  priority: must
  statement: >-
    A fact may carry qualifiers in facts.qualifiers: flat text values under
    keys from one closed list (`Ontic.Ontology.Qualifiers.keys/0`, with no
    confidence key), at most 8 per fact and 200 characters each; an unknown
    key, a value that is not text or one that is too long is refused and
    writes nothing. Qualifiers never enter object_key, so a statement keeps
    one standing fact, its sources and its retraction memory whatever its
    qualifiers say. They are set once: an assert or a replace that lands on
    an equal standing fact with other qualifiers answers
    `{:error, {:qualifiers_differ, ref}}` and writes nothing, and one with
    none, or with only another note, adds its sources and keeps the fact's
    own. A note can say that an agent sent a source message for a person. That
    is information only and changes no write, review state or sign-off. An agent's qualifier values pass the secret
    screen as `Ledger.transact` texts, like a value. A replacement carries
    the qualifiers it was given, a correction keeps the old fact's, a node
    merge moves a fact with its own, and a fold or a merge keeps the
    survivor's; a combine keeps only the qualifiers both sides hold with the
    same value. `ontology.assert` and `ontology.replace` take optional
    qualifiers, `Render.fact/1` leaves them out when there are none, and
    ontology.explain and the fact panel show them.
- id: ontic.ontology.req.derivations_review
  priority: must
  statement: >-
    assert/3 and replace/5, and the ontology.assert and ontology.replace
    tools, take derived_from: refs or ids of the facts the new one was
    derived from. Each must be a standing fact the caller's view may read,
    or the write is refused and writes nothing; the rows go in the audited
    fact_derivations table in the write's own change, never naming a fact
    as its own premise. The listener publishes even link-only changes on fact_derivations:global so readers can check their own premises. Unmerge retires only the premise links the merge
    added, including links on moved facts. A later merge can restore them.
    When a later merge reuses an active premise link, it keeps the link's
    settlement and records its use. Unmerge of the earlier merge then
    returns {:error, :changed_since} without retiring the shared link.
    A standing fact reads needs_review exactly while one of its active
    derivations is unsettled and names a premise that no longer
    stands (replaced or retired by any write: replace, a lost conflict,
    retract, override, combine, correct, a node or fact merge, ordering or
    Undo, but not by put_away/3). Nothing stores the flag, so undoing the write that retired a
    premise clears it. confirm/2, the fact panel's Confirm, settles those
    derivations by setting settled_at, never by deleting a row, and always
    writes the fact's row, even one confirmed before, so Undo of the
    confirm puts settled_at back. get/2 and explain/2 return the fact
    with derived_from and needs_review, derived_from naming only premises
    the view may read by the same domain rules as any fact read, and the
    ontology.get and ontology.explain tools show both. explain/2 also
    returns the changed premises. A fact row shows a Premise changed lamp,
    and the fact panel shows it with Confirm and Retract, above a note that
    names each changed premise by its statement, says what happened to it,
    puts its ref last and opens it.
- id: ontic.ontology.req.as_of_transaction_time
  priority: must
  statement: >-
    With as_of, search/2, facts_for/2 and neighbors/2, and the
    ontology.search, ontology.facts and ontology.neighbors tools, return
    the facts as Ontic held them at that time, independent of valid_at's
    world time: only facts inserted at or before it, each with the status,
    review, end_reason, world time, retirement and replaced_by it had then,
    read in one query from the old values of its first facts
    UPDATE in change_rows after that time, or its row as it is now when no
    update followed. A fact whose review is corrected now never reaches an
    agent view, whatever it was then, and nodes are read with their domains
    as they are now, so a work view never reads a personal row.
- id: ontic.ontology.req.neighbors_two_hops
  priority: must
  statement: >-
    neighbors/2 and the ontology.neighbors tool take depth 1 (the default)
    or 2, and no new tool. At depth 2 the direct links come first, then the
    links of the nodes one hop away, each marked hop 2 with the node it runs
    via, leaving out links back to the node itself. Predicate, kind,
    direction, valid_at, as_of and the view's domain hold on each hop, so a
    second hop starts only from a node reached by a link the view may read,
    and a work view never passes through a personal node to reach a work
    one. The second hop has its own cap (12, at most 500) and folds whole
    kinds into counts past it. Every fact ref it returns is served to the
    session like any other.
- id: ontic.ontology.req.timeline_pages
  priority: must
  statement: >-
    Ontic.Ontology.Timeline applies project visibility before choosing
    changes, loading their rows or checking for earlier decision mentions.
    It reads one page at a time: the newest limit (40)
    ledger changes that wrote one of the project's facts, older than a
    cursor at the previous page's oldest change time, and only those
    changes' rows, so a change never splits across pages. It orders by time
    alone (ontic.platform.list_ordering), so a page takes every change that
    shares its oldest time. SQL decides whether an insert is the first
    to name a decision node (no earlier insert of a project fact names it)
    and what review state each write left behind, so no read loads the
    project's whole history. A decision entry dated before the page's
    cursor is held for the next page, which sorts it among its own
    entries, so pages joined in order read the same as one list. The
    project page reads 80 changes at a time
    and Show earlier appends the next 40 entries from memory, reading the
    next 80 changes after the last cursor only when fewer than 40 are left.
- id: ontic.ontology.req.live_state_read_time
  priority: must
  statement: >-
    State that flips often is read, never stored as facts.
    `Ontology.with_live/2` folds into a pull request node the state of the
    newest PR watch on it (the active one first): open, merged or closed,
    checks, review, mergeable, when it was checked and a one-line summary;
    a work view reads only work watches. `Ontology.get/2` returns a node
    with it, `ontology.get` shows it as live, and the fact panel shows it
    for a pull request the fact links, marked Live on GitHub. Reading it
    writes no fact, no change and no history, so a CI or review flip never
    becomes a change, a conflict or an Undo. bw tickets and worktrees stay
    read-time too.
- id: ontic.ontology.req.kinetic_projection
  priority: must
  statement: >-
    Tracking a worker PR and recording an mcpd draft write no automatic graph
    nodes or links. A confirmed local delivery links its receipt artifact to
    its project without creating an agent identity link. Tracking still schedules
    Scribe independently for a confirmed repository. The intentional repo
    membership remains authoritative.
- id: ontic.ontology.req.starter_vocabulary_phase
  priority: must
  statement: >-
    Before Starter activation, Ontic.Ontology.Seeds.run!/0 runs only
    phase 1 on boot: it reconciles the self instance row and seeds the 14 core
    kinds and 14 approved link kinds, while writing zero private profile-domain
    rows, zero seeded agents, zero triage project and zero handover items.
    After activation, boot adds the missing Project manager template once
    using the chief of staff’s runtime. A chief still on a seeded text takes
    today's charter once (ontic.agents.seed_chief_of_staff). Later boots write
    nothing and never alter an agent text the owner wrote or existing profile
    mappings; on home and work it
    remains idempotent once current while preserving those seed sets' existing
    one-time upgrade contracts.
- id: ontic.ontology.req.project_archive
  priority: must
  statement: >-
    `projects.archived_at` is a nullable `system_only` timestamp managed through
    owner-only `Ontic.Projects.archive/2` (setting `archived_at` and unpinning
    `rail_pinned: false` while leaving the project's node, facts and threads
    intact) and `Ontic.Projects.unarchive/2`. `Ontic.Projects.list/1` excludes
    archived projects by default unless `include_archived: true` is passed,
    while direct lookups (`get/2`, `get_by_slug/2`) continue resolving archived
    projects. `/projects/:slug` (`#project-more`), `/projects/:slug/edit`, and
    `/projects` provide `Archive project` with Undo toast, `Show archived`, and
    `Restore`, and Project Overview's header provides an Autonomy status lamp
    and jump link to `#project-autonomy`.
```

```spec-scenarios
- id: ontic.ontology.scn.seeds_run_twice
  covers:
    - ontic.ontology.req.core_kinds_seeded
  given:
    - "an empty ontic_test database"
  when:
    - "priv/repo/seeds.exs runs, then runs again"
  then:
    - "kinds holds one approved row each for project, person, decision, artifact, conversation, meeting, Slack channel, Slack thread, note, ticket, repo, pull request, agent and domain"
    - "link kind stakeholder_of is approved, from person to project, with cardinality many"
    - "the second run leaves the kinds and link_kinds row counts unchanged"
- id: ontic.ontology.scn.unknown_predicate_refused
  covers:
    - ontic.ontology.req.predicate_is_approved_link_kind
  given:
    - "the seeded link kinds, none of them keyed blocked_by_maybe"
  when:
    - "the Triage PM asserts Zuri Yale blocked_by_maybe Support triage, citing Slack message C07TRIAGE 1732712345.000100"
  then:
    - "the assert returns an error that names blocked_by_maybe"
    - "no facts, sources, fact_sources or changes row was written"
- id: ontic.ontology.scn.proposed_link_kind_waits
  covers:
    - ontic.ontology.req.agents_propose_owner_approves
    - ontic.ontology.req.predicate_is_approved_link_kind
  given:
    - "the Triage PM proposed link kind escalates_to, from ticket to person, with cardinality many"
  when:
    - "the PM asserts bw-7q2 escalates_to Zuri Yale"
    - "the PM then tries to approve escalates_to"
    - "the owner approves escalates_to and the PM asserts the same fact again"
  then:
    - "the first assert and the PM's approval are refused and write nothing"
    - "one proposal pending item stays open until the owner's approval settles it"
    - "the assert after their approval writes one current fact"
- id: ontic.ontology.scn.same_triple_adds_source
  covers:
    - ontic.ontology.req.equal_fact_gains_sources
  given:
    - "a current fact Zuri Yale stakeholder_of Support triage citing Slack message C07TRIAGE 1732712345.000100"
  when:
    - "the Triage PM asserts the same triple citing bw ticket bw-7q2"
    - "the PM asserts it once more citing bw-7q2"
  then:
    - "one current fact exists for the triple, citing exactly those two sources"
    - "the repeated assert adds no fact_sources row"
- id: ontic.ontology.scn.concurrent_asserts_one_fact
  covers:
    - ontic.ontology.req.equal_fact_gains_sources
  given:
    - "the :concurrency suite on its own database outside the sandbox, with no fact for Zuri Yale stakeholder_of Support triage"
  when:
    - "8 tasks under Task.async_stream assert that triple at once, each citing a different Slack message"
  then:
    - "every task returns ok"
    - "exactly one current fact exists for the triple, and it cites all 8 messages"
- id: ontic.ontology.scn.single_valued_disagreement
  covers:
    - ontic.ontology.req.single_valued_disagreement_conflicts
  given:
    - "link kind poll_interval with cardinality one, and a current fact Support triage poll_interval 30 seconds"
  when:
    - "the Triage PM asserts Support triage poll_interval 60 seconds without replaces:"
  then:
    - "both facts read with status conflict"
    - "one open conflicts row names the two facts"
    - "one open conflict pending item points at that conflict"
- id: ontic.ontology.scn.concurrent_disagreement_one_conflict
  covers:
    - ontic.ontology.req.single_valued_disagreement_conflicts
  given:
    - "the :concurrency suite, and Support triage with no poll_interval fact"
  when:
    - "two tasks assert Support triage poll_interval 30 seconds and Support triage poll_interval 60 seconds at the same moment"
  then:
    - "two facts exist and exactly one open conflict names them"
- id: ontic.ontology.scn.many_valued_coexist
  covers:
    - ontic.ontology.req.single_valued_disagreement_conflicts
  given:
    - "link kind stakeholder_of with cardinality many, and a current fact Zuri Yale stakeholder_of Support triage"
  when:
    - "the Triage PM asserts Zuri Yale stakeholder_of Cedar"
  then:
    - "both facts are current and no conflict opens"
- id: ontic.ontology.scn.replace_in_order
  covers:
    - ontic.ontology.req.replacements_follow_world_time
  given:
    - "a current fact Support triage poll_interval 30 seconds, valid from 2026-10-22"
  when:
    - "replace/4 writes 60 seconds, valid from 2026-11-20, with a Slack message as evidence"
  then:
    - "the 30-second fact reads replaced, with valid_to 2026-11-20 and replaced_by_id set to the 60-second fact"
    - "the 60-second fact is current"
    - "an agent read of Support triage's facts lists the 30-second fact as replaced"
- id: ontic.ontology.scn.late_older_value_lands_replaced
  covers:
    - ontic.ontology.req.replacements_follow_world_time
  given:
    - "a current fact Support triage poll_interval 60 seconds, valid from 2026-11-20"
  when:
    - "the backfill merge writes the candidate Support triage poll_interval 30 seconds, observed 2026-10-22 in archive chunk 3"
  then:
    - "the 30-second fact lands with status replaced, valid_to 2026-11-20 and replaced_by_id set to the 60-second fact"
    - "the 60-second fact stays current"
    - "no conflicts row is written"
- id: ontic.ontology.scn.same_time_merge_conflict
  covers:
    - ontic.ontology.req.replacements_follow_world_time
  given:
    - "two candidates for Support triage poll_interval, 30 seconds and 45 seconds, both observed 2026-11-20"
  when:
    - "the backfill merge commits them"
  then:
    - "one open conflict names the two facts"
- id: ontic.ontology.scn.confirmed_fact_needs_evidence
  covers:
    - ontic.ontology.req.confirmed_fact_change_needs_evidence
  given:
    - "the owner confirmed the fact Support triage poll_interval 60 seconds"
  when:
    - "the Triage PM replaces it with 90 seconds and no evidence source"
    - "the PM replaces it with 90 seconds citing Slack message C07TRIAGE 1733300000.000200"
    - "the owner taps Override on the agent_changed pending item"
  then:
    - "the first replace writes nothing and returns a reason"
    - "after the second, 90 seconds is current, cites the Slack message and is marked changed by an agent, and one agent_changed pending item is open"
    - "after Override, 60 seconds is current again"
- id: ontic.ontology.scn.confirm_changed_batch
  covers:
    - ontic.ontology.req.confirmed_fact_change_needs_evidence
  given:
    - "two live facts with open agent_changed items"
  when:
    - "the owner confirms both facts in one batch and then undoes the change"
  then:
    - "one change confirms both facts and settles each item with its own fact ref in the receipt"
    - "undo restores both facts' prior review and reopens both items"
- id: ontic.ontology.scn.correct_keeps_sources
  covers:
    - ontic.ontology.req.correct_retires_and_keeps_sources
  given:
    - "an unreviewed fact Support triage poll_interval 45 seconds citing Slack message C07TRIAGE 1732712345.000100 and archive chunk 12"
  when:
    - "the owner corrects it to 60 seconds"
  then:
    - "a new fact holds 60 seconds with review confirmed, names the 45-second fact as corrected_from_id and cites one manual source, the owner's correction, and neither old source"
    - "the 45-second fact has retired_at set and review corrected"
    - "the fact's history shows the correction with the owner as its actor"
- id: ontic.ontology.scn.transient_error_keeps_source
  covers:
    - ontic.ontology.req.source_gone_only_on_not_found
  given:
    - "a source for one Slack message in C07TRIAGE, cited by two facts"
  when:
    - "source_gone/4 receives a timeout from mcpd for it"
    - "source_gone/4 then receives a definite not-found from Slack, and another one 25 hours later"
    - "a later read of the message succeeds"
  then:
    - "after the timeout, gone_at is still unset"
    - "after the first not-found only first_not_found_at is set"
    - "after the second, gone_at is set, both facts keep their rows, and both read with the source-gone mark"
    - "after the successful read, both marks are clear"
- id: ontic.ontology.scn.shared_source_row
  covers:
    - ontic.ontology.req.sources_are_pointers
  given:
    - "Slack message C07TRIAGE 1732712345.000100"
  when:
    - "two different facts are asserted citing that message, each with a 120-character excerpt"
  then:
    - "sources holds one row for kind slack_message and that locator, and both facts cite it"
- id: ontic.ontology.scn.long_excerpt_capped
  covers:
    - ontic.ontology.req.sources_are_pointers
  given:
    - "Slack message C07TRIAGE 1732799999.000300"
  when:
    - "the Triage PM asserts a fact citing that message with a 400-character excerpt"
  then:
    - "no fact_sources row holds an excerpt longer than 280 characters"
- id: ontic.ontology.scn.ref_shape_and_typos
  covers:
    - ontic.ontology.req.fact_refs_check_character
  given:
    - "1,500 facts asserted in the sandbox"
  when:
    - "every ref is inspected, and every single-character change of one valid ref is looked up"
  then:
    - "every ref is f- plus 7 characters whose last is the check character of the first 6, and all 1,500 refs differ"
    - "every changed ref fails the check, and explain/1 answers unknown fact for it"
- id: ontic.ontology.scn.ref_collision_retries
  covers:
    - ontic.ontology.req.fact_refs_check_character
  given:
    - "a ref generator stubbed to draw an existing fact's ref first"
  when:
    - "a new fact is asserted"
  then:
    - "the insert succeeds with a different, valid ref"
- id: ontic.ontology.scn.one_node_per_name
  covers:
    - ontic.ontology.req.nodes_unique_by_normalized_name
  given:
    - "a person node Zuri Yale"
  when:
    - "the Triage PM creates person 'zuri  york', lower case with two spaces"
    - "two extractor sessions create person Zuri Yale at the same moment"
    - "an extractor creates person Zak York"
  then:
    - "the first three calls return the existing node, and kind person holds one Zuri Yale node"
    - "Zak York gets its own node, and the near-match review list holds the pair"
    - "no node was merged"
- id: ontic.ontology.scn.corrected_value_hidden
  covers:
    - ontic.ontology.req.agent_reads_skip_retired
  given:
    - "a fact corrected from CANARY-CORRECTED to 60 seconds"
  when:
    - "the visibility sweep calls search, get, neighbors, facts and explain for every seeded definition with generated arguments"
  then:
    - "no response contains CANARY-CORRECTED"
- id: ontic.ontology.scn.work_session_skips_personal
  covers:
    - ontic.ontology.req.work_sessions_never_read_personal
  given:
    - "the personal project Cedar UI redesign with a decision node and a fact about it"
    - "the work project Support triage"
  when:
    - "a Triage PM session on Claude work, a work profile, searches for redesign and asks for the neighbors of the owner's person node"
    - "a chief of staff session on Claude personal runs the same search"
  then:
    - "the work session gets no node, fact, source or neighbor from Cedar UI redesign"
    - "the chief of staff's search returns the Cedar UI redesign project"
- id: ontic.ontology.scn.agent_write_names_turn
  covers:
    - ontic.ontology.req.changes_record_actor
  given:
    - "a Triage PM session on its turn 4"
  when:
    - "the PM asserts Zuri Yale stakeholder_of Support triage"
  then:
    - "a change record names the agent triage-pm, that session and turn 4 as the actor, with its time"
    - "the fact cites a harness_turn source that points at that session and turn 4"
- id: ontic.ontology.scn.artifacts_found_after_turn
  covers:
    - ontic.ontology.req.artifacts_linked_at_turn_end
  given:
    - "a fake-harness Triage PM session on Support triage whose turn writes poller-timeline.html, writes a vault field note and publishes one Exoterm artifact, and never calls link_artifact"
  when:
    - "the turn ends"
  then:
    - "three artifact nodes exist, each linked to Support triage, to the Triage PM and to the session's conversation"
    - "the turn's report lists all three"
- id: ontic.ontology.scn.exoterm_publish_linked
  covers:
    - ontic.ontology.req.artifacts_linked_at_turn_end
  given:
    - "a fake-harness Triage PM session on Support triage whose turn calls exoterm-artifacts' artifact_publish titled Poller report, and Exoterm answers with the artifact as JSON whose url is /artifacts/<id>"
  when:
    - "the turn ends"
  then:
    - "the turn's report lists one artifact named Poller report with the URL https://exoterm.dev/artifacts/<id>, and its node is linked to Support triage and to the Triage PM"
- id: ontic.ontology.scn.rewritten_artifact_one_node
  covers:
    - ontic.ontology.req.artifacts_linked_at_turn_end
  given:
    - "the artifact node for poller-timeline.html from an earlier turn"
  when:
    - "a later turn writes poller-timeline.html again and the agent calls link_artifact for it"
  then:
    - "one artifact node exists for that file"
- id: ontic.ontology.scn.agent_creates_project
  covers:
    - ontic.ontology.req.projects_have_nodes
  given:
    - "a chief of staff session"
  when:
    - "it creates project Case routing through projects.create"
  then:
    - "Case routing's domain is personal"
    - "a node of kind project exists for Case routing"
    - "one open report pending item names Case routing"
- id: ontic.ontology.scn.old_conflict_still_open
  covers:
    - ontic.ontology.req.pending_items_never_expire
  given:
    - "a conflict pending item opened 2026-11-01"
  when:
    - "open pending items are listed with now set to 2026-12-04"
    - "the owner then resolves the conflict, keeping the 60-second fact"
  then:
    - "the item lists as open on 2026-12-04"
    - "after the resolution the item is settled and records the change that settled it"
- id: ontic.ontology.scn.fifteen_links_fold
  covers:
    - ontic.ontology.req.neighbors_capped_at_twelve
  given:
    - "a decision node Poll every 60 seconds with 15 direct links, to 9 tickets, 4 people and 2 artifacts"
  when:
    - "neighbors/2 runs on it"
  then:
    - "it returns the 4 people, the 2 artifacts and one fold entry for ticket with count 9"
    - "no entry is two hops away"
- id: ontic.ontology.scn.twelve_links_no_fold
  covers:
    - ontic.ontology.req.neighbors_capped_at_twelve
  given:
    - "a node with exactly 12 direct links"
  when:
    - "neighbors/2 runs on it"
  then:
    - "it returns all 12 items and no fold entry"
- id: ontic.ontology.scn.whole_word_search
  covers:
    - ontic.ontology.req.search_whole_words
  given:
    - "a thread named Card reader installed, one named Stale prices, workers named Back up shelf, one named Backstops of the wall, and the fact that nothing is paid twice"
  when:
    - "Ontic.Search.search/2 runs for stalled, for backstop and for zzqxv nothing"
  then:
    - "stalled and zzqxv nothing find nothing, and backstop finds only Backstops of the wall"
- id: ontic.ontology.scn.misspelled_search
  covers:
    - ontic.ontology.req.search_matches_near_spellings
  given:
    - "the node Quokka migration and a fact whose value is Rotate the wombat token"
  when:
    - "Ontic.Ontology.search/2 runs for quoka migration and for wombt"
  then:
    - "the first finds the node and the second the fact"
- id: ontic.ontology.scn.repo_search
  covers:
    - ontic.ontology.req.search_projects_by_repo
    - ontic.ontology.req.search_unopened_repos
  given:
    - "the pinned initiative Quokka, the unpinned repo project Mobile app for acme/quokka in the folder numbat-app, and local repos kangaroo, kangaroo-ml, kangaroo-web and old-kangaroo"
  when:
    - "Ontic.Search.search/2 runs for quokka, numbat-app and Kangaroo"
  then:
    - "quokka lists Quokka ahead of Mobile app and no repo, since a project tracks acme/quokka"
    - "numbat-app finds Mobile app"
    - "Kangaroo lists the repos kangaroo, kangaroo-ml, kangaroo-web, then old-kangaroo"
- id: ontic.ontology.scn.timeline_order
  covers:
    - ontic.ontology.req.timeline_newest_first
  given:
    - "Support triage with a decision on 2026-10-22, a decision on 2026-11-20 and a correction on 2026-12-04 at 09:12"
    - "the owner's last visit to Support triage at 2026-12-03 18:40"
    - "a fact change on Cedar on 2026-12-01"
  when:
    - "the timeline for Support triage is built"
  then:
    - "entries read the 2026-12-04 correction, the you-were-here marker, the 2026-11-20 decision, then the 2026-10-22 decision"
    - "the correction shows the new value once, and the October decision keeps its original date and value"
    - "month breaks separate the December, November and October entries"
    - "the Cedar change does not appear"
- id: ontic.ontology.scn.third_value_after_keep_both
  covers:
    - ontic.ontology.req.conflicts_name_standing_facts
    - ontic.ontology.req.single_valued_disagreement_conflicts
  given:
    - "Support triage poll_interval 30 seconds and 60 seconds, which the owner kept both"
  when:
    - "the Triage PM asserts 90 seconds, then the owner keeps 90 seconds over 30 seconds"
  then:
    - "after the assert all three facts read conflict and two open conflicts name 90 seconds, one with each kept value"
    - "after the owner's choice 30 seconds reads replaced by 90 seconds, and 60 seconds and 90 seconds still read conflict under one open conflict"
- id: ontic.ontology.scn.keep_older_after_keep_both
  covers:
    - ontic.ontology.req.conflicts_name_standing_facts
  given:
    - "Support triage poll_interval 30 seconds and 60 seconds, which the owner kept both, and 90 seconds asserted after them, so two conflicts are open"
  when:
    - "the owner keeps 30 seconds over 90 seconds, then taps Undo"
  then:
    - "after their choice 90 seconds reads replaced by 30 seconds, 30 seconds and 60 seconds read current and no conflict is open"
    - "after the Undo exactly the two conflicts from before are open, each with its item, and all three facts read conflict"
- id: ontic.ontology.scn.correct_settles_conflict
  covers:
    - ontic.ontology.req.conflicts_name_standing_facts
  given:
    - "an open conflict between Support triage poll_interval 30 seconds and 60 seconds"
  when:
    - "the owner corrects 60 seconds to 45 seconds, then taps Undo"
  then:
    - "after the correction 45 seconds is current and confirmed, 30 seconds reads replaced by it, and the conflict and its item are settled with a receipt starting 'Corrected to 45 seconds'"
    - "after the Undo the conflict and its item are open again and 30 seconds and 60 seconds read conflict"
- id: ontic.ontology.scn.combine_conflict
  covers:
    - ontic.ontology.req.combine_conflict
    - ontic.ontology.req.conflicts_name_standing_facts
  given:
    - "an open conflict between Support triage poll_interval 30 seconds, from a Slack message on 2026-11-01, and 60 seconds, from another Slack message on 2026-11-05, both from the Triage PM's turn 3, and 30 seconds also citing the second message"
  when:
    - "the Triage PM tries to combine them, then the owner combines them as '30 seconds, 60 at peak', then combines them again, then taps Undo"
  then:
    - "the Triage PM's combine is refused and writes nothing"
    - "after the owner's combine one confirmed current fact holds '30 seconds, 60 at peak' from 2026-11-05, citing the turn and both Slack messages once each"
    - "30 seconds and 60 seconds read replaced by it, the conflict reads resolved combined, and its item is settled"
    - "the second combine answers {:error, :resolved}"
    - "after the Undo the combined fact is retired, 30 seconds and 60 seconds read conflict, and the conflict and its item are open"
- id: ontic.ontology.scn.replace_hands_conflict_over
  covers:
    - ontic.ontology.req.conflicts_name_standing_facts
  given:
    - "an open conflict between Support triage poll_interval 30 seconds and 60 seconds"
  when:
    - "the Triage PM replaces 30 seconds with 75 seconds, citing a Slack message"
  then:
    - "the old conflict is resolved, keeping 60 seconds"
    - "one open conflict names 75 seconds and 60 seconds, and both read conflict"
- id: ontic.ontology.scn.undo_kind_approval
  covers:
    - ontic.ontology.req.kind_approval_undo
  given:
    - "the Triage PM's proposals of kind vendor and link kind supplied_by, each with an open proposal item"
  when:
    - "the owner approves each from home and then Undo runs on each approval's change"
  then:
    - "vendor and supplied_by read proposed again and both proposal items are open"
    - "creating a vendor node is refused as a proposed kind"
- id: ontic.ontology.scn.agent_kind_apart
  covers:
    - ontic.ontology.req.agents_apart_from_people
  given:
    - "a migrated database"
  when:
    - "the ontology seeds run twice"
  then:
    - "agent has family agents and glyph agent, person has family people, and the second run adds no kind"
- id: ontic.ontology.scn.kinds_outside_link_refused
  covers:
    - ontic.ontology.req.link_kinds_check_kinds
  given:
    - "the conversation cedar-4c, the ticket CP-2 and the person Zuri Yale"
  when:
    - "cedar-4c works_on CP-2 and Zuri Yale works_on cedar-4c are asserted"
  then:
    - "the first returns the from error, the second returns the to error, and neither writes a fact, source, fact source or change"
    - "a relates_to assertion from the conversation to the ticket succeeds"
- id: ontic.ontology.scn.tool_assert_writes_no_node
  covers:
    - ontic.ontology.req.link_kinds_check_kinds
  given:
    - "a tool call asserting works_on from a new conversation"
  when:
    - "the tool plans the nodes"
  then:
    - "it says works_on does not run from conversation and names person or agent, with no node written"
- id: ontic.ontology.scn.kinetic_pr_once
  covers:
    - ontic.ontology.req.kinetic_projection
  given:
    - "a work project with a repo node and a worker on a ticket that the Triage PM started"
  when:
    - "the track records the worker's PR acme/cedar#N, then the PR is recorded again"
  then:
    - "neither recording creates a PR or ticket node"
    - "tracking still checks the confirmed repository for Scribe"
- id: ontic.ontology.scn.kinetic_sent_draft
  covers:
    - ontic.ontology.req.kinetic_projection
  given:
    - "a Triage PM Slack reply draft to the #support-triage thread"
  when:
    - "mcpd sends it, then a second sent outcome arrives"
  then:
    - "no artifact node or identity link records the sent draft"
    - "the second outcome answers decided and writes nothing"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.ontology.req.runtime_impact
    - ontic.ontology.req.signed_truth
    - ontic.ontology.req.project_truth
    - ontic.ontology.req.turn_truth
    - ontic.ontology.req.source_read_compatibility
    - ontic.ontology.req.scribe
    - ontic.ontology.req.starter_confirmation
    - ontic.ontology.req.core_kinds_seeded
    - ontic.ontology.req.decision_records
    - ontic.ontology.req.predicate_is_approved_link_kind
    - ontic.ontology.req.agents_propose_owner_approves
    - ontic.ontology.req.equal_fact_gains_sources
    - ontic.ontology.req.single_valued_disagreement_conflicts
    - ontic.ontology.req.replacements_follow_world_time
    - ontic.ontology.req.confirmed_fact_change_needs_evidence
    - ontic.ontology.req.correct_retires_and_keeps_sources
    - ontic.ontology.req.source_gone_only_on_not_found
    - ontic.ontology.req.sources_are_pointers
    - ontic.ontology.req.statement_qualifiers
    - ontic.ontology.req.live_state_read_time
    - ontic.ontology.req.fact_refs_check_character
    - ontic.ontology.req.nodes_unique_by_normalized_name
    - ontic.ontology.req.merge_nodes
    - ontic.ontology.req.merge_review_list
    - ontic.ontology.req.merge_by_hand
    - ontic.ontology.req.merge_facts
    - ontic.ontology.req.retract
    - ontic.ontology.req.retraction_memory
    - ontic.ontology.req.remember
    - ontic.ontology.req.recall
    - ontic.ontology.req.linked_recall
    - ontic.ontology.req.fact_sync
    - ontic.ontology.req.merges_travel
    - ontic.ontology.req.recall_beside
    - ontic.ontology.req.compare
    - ontic.ontology.req.put_away
    - ontic.ontology.req.put_away_stays_away
    - ontic.ontology.req.end_reason_recorded
    - ontic.ontology.req.agent_reads_skip_retired
    - ontic.ontology.req.personal_fact_own_entry
    - ontic.ontology.req.work_sessions_never_read_personal
    - ontic.ontology.req.changes_record_actor
    - ontic.ontology.req.artifacts_linked_at_turn_end
    - ontic.ontology.req.projects_have_nodes
    - ontic.ontology.req.pending_items_never_expire
    - ontic.ontology.req.neighbors_capped_at_twelve
    - ontic.ontology.req.typed_values
    - ontic.ontology.req.links_never_loop
    - ontic.ontology.req.search_whole_graph
    - ontic.ontology.req.world_time_snapshots
    - ontic.ontology.req.neighbors_filters
    - ontic.ontology.req.search_any_text
    - ontic.ontology.req.search_short_text
    - ontic.ontology.req.search_whole_words
    - ontic.ontology.req.search_matches_near_spellings
    - ontic.ontology.req.search_projects_by_repo
    - ontic.ontology.req.search_unopened_repos
    - ontic.ontology.req.timeline_newest_first
    - ontic.ontology.req.conflicts_name_standing_facts
    - ontic.ontology.req.combine_conflict
    - ontic.ontology.req.kind_approval_undo
    - ontic.ontology.req.agents_apart_from_people
    - ontic.ontology.req.link_kinds_check_kinds
    - ontic.ontology.req.derivations_review
    - ontic.ontology.req.as_of_transaction_time
    - ontic.ontology.req.neighbors_two_hops
    - ontic.ontology.req.timeline_pages
    - ontic.ontology.req.kinetic_projection
    - ontic.ontology.req.starter_vocabulary_phase
    - ontic.ontology.req.project_archive
```
