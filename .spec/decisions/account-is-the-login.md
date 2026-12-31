---
id: ontic.decision.account_is_the_login
status: accepted
date: 2026-12-26
affects:
  - ontic.platform
  - ontic.domains
  - ontic.web.threads
  - ontic.web.shell
---

# The account is the login, on every machine

## Context

A profile's name only says where an account is signed in on one machine. "default" on one and a named profile on another can be the same account, and the same name can be two accounts. Usage matched by name showed one account's numbers for another's.

## Decision

- An account is the harness, the email and the organization, as the harness itself reports them. One email can sit in two organizations, so the email alone is not enough.
- Machines compare a digest of the three. A login that does not report all of them matches nothing. Ontic never guesses from a profile's name or folder.
- Usage belongs to the account. Every login of it shows the newest reading any linked machine has.
- An account signed in under several profiles of one machine is one ring and one entry in the thread's Usage panel. The pickers' rule holds: the open thread's login, else a named profile before default. Every profile stays pickable and stays on /usage.
- The Work or Personal mark belongs to the account. The owner marks it once and it counts on every linked machine where the account is signed in. When two machines disagree, the owner's newest choice wins. A mark the system set never beats one the owner set. A machine linked for one domain sees only the logins of that domain, so its mark counts only for an account that has none, and never changes one.
- Something that starts on another machine takes the login of the same account there. When there is none, or its mark is the other domain's, it takes the default of that machine. The answer says which.
- A mark is still only a default and refuses nothing.
- A new sign-in under a profile is a new account. Numbers read before it stay with the old one.
- There is no page to map profiles by hand. The match follows from the sign-ins.

## Consequences

A profile that signs in to an account nobody marked has no mark. The marks a linked machine sends count as the owner's, since every linked machine is theirs.

A machine tells a linked one which account a login is only when that machine may see the login. Antigravity and Grok report no account, so their logins keep their own numbers.
