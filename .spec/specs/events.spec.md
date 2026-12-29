# Events

An agent hears of what happens in other services, such as a message in a channel or a new issue, without looking there again and again. It says once what it wants, and Ontic looks for it.

```spec-meta
id: ontic.events
kind: module
status: draft
summary: "Ontic.Events keeps who wants to hear what of which source, reads each source once however many want it, and keeps which event each subscription matched. A source is one login of one service, read by an adapter (Ontic.Events.Provider) that only reads. The tables are unaudited, like watches. With no subscription there is no process, no timer and no job."
surface:
  - lib/ontic/events.ex
  - lib/ontic/events/provider.ex
  - lib/ontic/events/filter.ex
  - lib/ontic/events/source.ex
  - lib/ontic/events/subscription.ex
  - lib/ontic/events/record.ex
  - lib/ontic/events/match.ex
  - lib/ontic/jobs/event_poll.ex
decisions:
  - ontic.decision.event_subscriptions
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.events.source
  priority: must
  statement: "A source is a provider, a workspace and a login, as the service names both, in one domain, and stands once. Its cursor is the adapter's own map. It keeps when it was last read and the error of its last read, with secrets taken out, which the next read that works takes away. A service that wants no request for some seconds is not asked before they are over, also not for a new subscription."
- id: ontic.events.subscribe
  priority: must
  statement: "`subscribe/2` makes a subscription for the session's own chat, thread or worker (`Ontic.Watches.target/1`), on a login of this machine that serves the domain that place is in now. With one login it need not be named, with more the answer names them. `subscribe/3` takes the place and who asks, a session or the owner, under the same rules. The same wish again answers the subscription there is, a paused one too. Nobody ends, pauses or resumes another's subscription."
- id: ontic.events.silent_start
  priority: must
  statement: "Nothing that happened before a subscription counts for it. It is starting until a whole read that began after it was saved to its last page, and matches nothing until then. No clock is compared. Its first read runs at once. The other subscriptions of the source match in that read as always."
- id: ontic.events.pause
  priority: must
  statement: "A paused subscription matches nothing and stays until it is resumed or ends. A source whose subscriptions are all paused is not read and keeps no events. Resuming looks again whether the place is there and in the same domain, and starts silent: nothing from before it counts, also not from a read that ran meanwhile. One that has ended is not resumed."
- id: ontic.events.filter
  priority: must
  statement: "A filter is a map of field to a list of texts: kinds, resources, subjects, actors and text_any. An event matches when every field that is set holds one of its values, and an empty filter matches all. text_any looks for its texts anywhere in the event's text, in any letter case, with no patterns. A field the source does not know, a value that is no list of texts and an empty one are refused with a sentence."
- id: ontic.events.records
  priority: must
  statement: "An event has a key that is the same each time it is read. One that no subscription wanted keeps its key and time alone. One that matched keeps what its reader gets: names of at most 200 bytes, a text of at most 1,500 and whether its author is from outside, which holds unless the adapter knows better, with secrets taken out before anything is cut. A text that could not be screened and a name that is not clean are left out. Events are deleted after 7 days, with their matches, at the end of each read of any source. When the last subscription of a source ends or pauses, all its events go, its cursor starts anew, and a read that still runs saves nothing."
- id: ontic.events.once
  priority: must
  statement: "An event matches a subscription once. It is kept once for its source and key, only an event that is new is matched, and a match stands once for its subscription and event, held by the database."
- id: ontic.events.one_read
  priority: must
  statement: "Two reads of one source never run at once. The lock belongs to the process that reads, so one that dies or a restart leaves none behind. A page is saved in one transaction with its events, matches and the cursor, only while the cursor is still the one the read started from, else nothing of it is saved. The next read goes on from the last page that was saved."
- id: ontic.events.ends
  priority: must
  statement: "A subscription has no end date. It ends when its place unsubscribes, when that place is gone (`Ontic.Watches.gone/1`, `Ontic.Watches.cancel_for_target/3`), or when it moved to the other domain, which is looked up before each read and again before its events are matched. It stays with its reason and never vanishes silently."
- id: ontic.events.off
  priority: must
  statement: "One `Ontic.Jobs.EventPoll` follows a source while it has a subscription, every 60 seconds, and waits until Recovery is done. The end of the last subscription takes the waiting job away, and a job that runs then puts none after it. With no subscription there is no process, timer, query or job. A job that a stop of Ontic cut goes on at the next start (`Ontic.Watches.Reconcile`)."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.events.source
    - ontic.events.subscribe
    - ontic.events.silent_start
    - ontic.events.pause
    - ontic.events.filter
    - ontic.events.records
    - ontic.events.once
    - ontic.events.one_read
    - ontic.events.ends
    - ontic.events.off
```
