# People and external accounts

```spec-meta
id: ontic.people
kind: module
status: draft
summary: External accounts record where Slack, Jira and GitHub authors were observed and carry their ids through to sources; the owner links an account to a person of its own domain, and briefs and ontology reads name a person's accounts.
surface:
  - lib/ontic/people.ex
  - lib/ontic/people/account.ex
decisions:
  - ontic.decision.people_accounts
  - ontic.decision.ledger_transact
  - ontic.decision.continuous_source_refresh
```

```spec-requirements
- id: ontic.people.req.accounts_keyed
  priority: must
  statement: "Accounts are unique by system, workspace and external id, including when workspace is null. A Slack id identifies a user or bot. A bare username writes nothing. Inside the caller's ledger change an observation advances the last or moves back the first seen time when it extends that range. A repeat inside the range writes no audit row."
- id: ontic.people.req.slack_authors_captured
  priority: must
  statement: "Slack fetch preserves each raw author id. Backfill observes it when it stores chunk items and carries the account id from the cited item through to the candidate and source. A merge citation fills a missing source author if it now knows the account. Refresh observes authors of new messages and stores their account ids. Without an id-shaped author no account is written and the author field stays null. A source's locator and dedupe key do not depend on its author."
- id: ontic.people.req.link_account_domain_safe
  priority: must
  statement: "`Ontic.People.link_account/3` links one account to one standing person node in one ledger change that names its actor, and only when asked: nothing links an account by name. The account's domains are those of the projects whose sources it wrote (`People.domains/1`). A link to a person of another domain, counting a node of a personal project as personal, or of an account seen in both domains, is refused with `{:error, :cross_domain}`; an account no source shows is refused with `{:error, :unobserved}`; and a refusal writes nothing. Linking again to the same person writes nothing. A person read through `Ontology.get/2`, `ontology.get` or the fact panel lists its linked accounts by system and id."
- id: ontic.people.req.observed_once_per_refresh
  priority: must
  statement: "A refresh observes each account once (`People.observe_all!/1`): one upsert per account over the earliest and latest time it saw that author, so continuous refresh moves `last_seen` at most once per account per tick instead of once per message."
- id: ontic.people.req.jira_and_github_accounts
  priority: must
  statement: "Accounts take the systems slack_user, slack_bot, jira_user and github_user, and never an email. A Jira issue a refresh adds records its reporter, as mcpd names them, as a jira_user account and carries that account's id on the issue's sources row. A source kind that names a GitHub login observes it as a github_user account the same way."
- id: ontic.people.req.author_key_shared
  priority: must
  statement: "`People.author_key/2` alone decides which account a source's author names: a Slack user or bot id, any Jira reporter as a jira_user, nothing for a bare Slack username. Refresh and the backfill's source chunks both use it, so a Jira backfill chunk observes each issue's reporter and carries the account id on its chunk item, as a Slack chunk does."
- id: ontic.people.req.accounts_read_in_batch
  priority: must
  statement: "`People.accounts_by_node/1` reads the accounts linked to many person nodes in one query, and `ontology.search` attaches them to the person nodes it returns that way, so a search never reads accounts once per node. `People.accounts_for_project/2` lists the accounts that wrote a project's sources, last seen first, and names an account's linked person only when the given scope sees that person (`Ontology.visible_nodes/2`), so a work read never learns a personal person's name."
- id: ontic.people.req.brief_names_accounts_once
  priority: must
  statement: "A brief's People section names each person's linked accounts once, on that person's newest line, as (accounts: Slack U..., Jira ...), read in one query for all the people shown and added before the brief's token cap counts the lines, so the handles never push the brief past its budget. A brief with no person reads no accounts."
```

```spec-scenarios
- id: ontic.people.scn.account_key_unique
  covers:
    - ontic.people.req.accounts_keyed
  given:
    - "a Slack user id, a bot id and a bare username"
  when:
    - "the user id is seen at a later time, then at an earlier time, then at the later time again"
  then:
    - "one user account spans both times and the repeat adds no change row"
    - "the bot id gives a bot account, the username writes nothing and the database refuses a duplicate with a null workspace"
- id: ontic.people.scn.slack_authors_captured
  covers:
    - ontic.people.req.slack_authors_captured
    - ontic.backfill.chunks_keep_no_text
  given:
    - "a Slack chunk with one user message and one bot message"
  when:
    - "a candidate cites the user message, the merge runs and refresh fetches a newer message from that user"
  then:
    - "each chunk item holds its account id and no message text"
    - "the candidate and both user sources carry the same account id, and their locators name only the channel and timestamp"
- id: ontic.people.scn.brief_names_accounts_once
  covers:
    - ontic.people.req.brief_names_accounts_once
  given:
    - "a triage person with two notes and a linked Slack account"
  when:
    - "the Triage PM's context block is built"
  then:
    - "the account's id appears once, on the person's newest note"
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.people.req.accounts_keyed
    - ontic.people.req.slack_authors_captured
    - ontic.people.req.link_account_domain_safe
    - ontic.people.req.observed_once_per_refresh
    - ontic.people.req.jira_and_github_accounts
    - ontic.people.req.author_key_shared
    - ontic.people.req.accounts_read_in_batch
    - ontic.people.req.brief_names_accounts_once
```
