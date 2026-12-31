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
  - lib/ontic/events/delivery.ex
  - lib/ontic/events/deliveries.ex
  - lib/ontic/events/message.ex
  - lib/ontic/events/mcpd.ex
  - lib/ontic/events/sentry.ex
  - lib/ontic/events/slack.ex
  - lib/ontic/events/jira.ex
  - lib/ontic/events/adf.ex
  - lib/ontic/events/linked.ex
  - lib/ontic/events/along.ex
  - lib/ontic/events/wish.ex
  - lib/ontic/events/outgoing.ex
  - lib/ontic/events/home.ex
  - lib/ontic/events/reader.ex
  - lib/ontic/events/lead.ex
  - lib/ontic/events/move.ex
  - lib/ontic_web/peer/events_controller.ex
  - lib/ontic/jobs/event_poll.ex
  - lib/ontic/jobs/event_wake.ex
  - lib/ontic/jobs/event_lead.ex
decisions:
  - ontic.decision.event_subscriptions
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.events.source
  priority: must
  statement: "A source is a provider, a workspace and a login, as the service names both, in one domain, and stands once. Its cursor is the adapter's own map. It keeps when it was last read and the error of its last read, with secrets taken out, which the next read that works takes away. A service that wants no request for some seconds is not asked before they are over, also not for a new subscription."
- id: ontic.events.failing_login
  priority: must
  statement: "A login that somebody listens to and that failed 10 reads in a row is one row on Home, of the kind failed_login, with the error of its last read, Open Services and Mark handled. Reads come once a minute while the machine is awake, so a night of sleep and the first failed read after it make no row. A read that works ends the count, and the row leaves. A pause the service asked for and a linked machine that is away do not count, since they say nothing of the login. Mark handled puts the row away until the login worked again and then fails anew. The row stands where the agents listen, also for a login that a linked machine reads, and no snapshot carries it to another machine."
- id: ontic.events.connect
  priority: must
  statement: "A login starts out not connected. `connect/3` connects one that the owner turned on, and only a connected one can be subscribed to and is read. A wish for another is refused with a sentence that names Settings. `disconnect/1` ends the reads and forgets the events, and what waits to be sent is dropped. The subscriptions stay as they are, hear nothing, and start silent when the login is connected again. One that was paused stays paused. `services/1` lists each service with its logins in the domains it is asked for, also one that cannot be read now, with the reason. Asked for one domain it does not say that a service has no login at all, since that tells of the other domain. A connected login stays on it while its service does not name it, so that it can be turned off."
- id: ontic.events.subscribe
  priority: must
  statement: "`subscribe/2` makes a subscription for the session's own chat, thread or worker (`Ontic.Watches.target/1`), on a connected login of this machine, or of a linked one it names (req linked), that serves the domain that place is in now, or work for a personal place (req crossing). With one login it need not be named, with more the answer names them. `subscribe/3` takes the place and who asks, a session or the owner, under the same rules. The same wish again answers the subscription there is, a paused one too. Nobody ends, pauses or resumes another's subscription."
- id: ontic.events.silent_start
  priority: must
  statement: "Nothing that happened before a subscription counts for it. It is starting until a whole read that began after it was saved to its last page, and matches nothing until then. No clock is compared. Its first read runs at once. The other subscriptions of the source match in that read as always."
- id: ontic.events.pause
  priority: must
  statement: "A paused subscription matches nothing and stays until it is resumed or ends. A source whose subscriptions are all paused is not read and keeps no events. Resuming looks again whether the place is there and in the same domain, refuses while it is in the other one, and starts silent: nothing from before it counts, also not from a read that ran meanwhile. One that has ended is not resumed."
- id: ontic.events.update
  priority: must
  statement: "`update/4` changes an open subscription of a place, which keeps its id and what it heard. A named filter field replaces that field, an empty list takes it away and the others stay. With another filter it has a new revision: a new `wish_id`, what waited under the old filter is dropped, and it starts silent. A paused one stays paused. The same filter changes nothing, and one that another subscription of the place has is refused. Until `muted_until` it matches nothing, also not later, what waited is dropped, and it goes on without a new start. At `expires_at` it hears nothing more and ends with that reason at the next read, once nothing it heard waits to be told. `recent/3` answers its newest matches of a week."
- id: ontic.events.filter
  priority: must
  statement: "A filter is a map of field to a list of texts: kinds, resources, subjects, actors and text_any. An event matches when every field that is set holds one of its values, and an empty filter matches all but the kinds its adapter keeps for who names them (`asked_kinds/0`). An event can name several places, and one of them is enough for resources. text_any looks for its texts anywhere in the event's text and actors for a whole name, both in any letter case, with no patterns. A field the source does not know, a value that is no list of texts and an empty one are refused with a sentence."
- id: ontic.events.records
  priority: must
  statement: "An event has a key that is the same each time it is read. One that no subscription wanted keeps its key and time alone. One that matched keeps what its reader gets: names of at most 200 bytes, a text of at most 1,500 and whether its author is from outside, which holds unless the adapter knows better, with secrets taken out before anything is cut. A text that could not be screened and a name that is not clean are left out. Events are deleted after 7 days, with their matches, at the end of each read of any source, but never one that waits to be told. It is told late, with its own time. When the last subscription of a source ends or pauses, all its events go, its cursor starts anew, and a read that still runs saves nothing."
- id: ontic.events.once
  priority: must
  statement: "An event matches a subscription once. It is kept once for its source and key, only an event that is new is matched, and a match stands once for its subscription and event, held by the database."
- id: ontic.events.one_read
  priority: must
  statement: "Two reads of one source never run at once. The lock belongs to the process that reads, so one that dies or a restart leaves none behind. A page is saved in one transaction with its events, matches and the cursor, only while the cursor is still the one the read started from, else nothing of it is saved. The next read goes on from the last page that was saved."
- id: ontic.events.ends
  priority: must
  statement: "A subscription has no end date unless it was given one (req update). It ends when its place unsubscribes, when that place is gone (`Ontic.Watches.gone/1`, `Ontic.Watches.cancel_for_target/3`), or at a time it was given. When its place moved to the other domain, which is looked up before each read and again before its events are matched, it is paused with that reason, what waited is dropped, and resuming is refused until the place is back. It stays with its reason and never vanishes silently."
- id: ontic.events.off
  priority: must
  statement: "One `Ontic.Jobs.EventPoll` follows a source while it has a subscription, every 60 seconds, and waits until Recovery is done. The end of the last subscription takes the waiting job away, and a job that runs then puts none after it. With no subscription there is no process, timer or job. A job that a stop of Ontic cut goes on at the next start (`Ontic.Watches.Reconcile`). One that failed for good is made again by `Ontic.Jobs.ReliabilitySweep`, which looks every 2 minutes for a source that is wanted and has no job."
- id: ontic.events.group
  priority: must
  statement: "A subscription has at most one message waiting, and each new match joins it. It goes out 15 seconds after the last one joined, at most 60 seconds after the first, so what gathered while the machine slept is one turn. A match points to its message, which keeps its kind, its state (waiting, sending, woken, failed or dropped), the reason and the turn that read it."
- id: ontic.events.digest
  priority: must
  statement: "After 12 wakes of a subscription in the last hour, its next message is a digest that waits an hour. It lists the facts and links without the texts. No subscription is held or paused for being loud."
- id: ontic.events.wake
  priority: must
  statement: "One event wakes a place once. The message and its `Ontic.Jobs.EventWake` are saved with the page that brought the event. It is closed before it goes out, so nothing joins what is being sent, and goes through `Ontic.Watches.Deliver` under one message id at each try. One that a session of the place has read is not sent again, also after a restart or in a new session. The subscription, the place and its domain are read again right before. A pause and an end drop what waits. An error is tried 10 times, then the message is failed with the reason. So is one whose job is gone, or that waited for 14 days, at the next read of any source."
- id: ontic.events.changed
  priority: must
  statement: "`{:events_changed, source_id}` goes out on `Ontic.Events.topic/0` after the commit when the source is connected or disconnected, when a subscription of it starts, becomes active, pauses, resumes or ends, when a page brought a match, when the source's error comes, changes or goes, and when a message is sent, fails, is dropped or is read by a turn. A read that found nothing says nothing."
- id: ontic.events.outside_text
  priority: must
  statement: "Words from a service are data. They reach a session as a peer's message without a sender, never as the owner's, so they count for no approval and no agreement. Ontic's header names the service, says that it is data only and stands also over a text that starts with a slash. Every line with a word from the service, names too, starts with `> `, without control characters and those that turn or hide text. An author who may be from outside brings the facts and the link alone, unless the owner turned the text on for that source (`Events.tell_outside_text/2`, in Settings, off at first). Then it comes as every text does, screened and marked, under the switch as it stands when the message goes out. One message holds at most 1,500 bytes from the service. Texts that do not all fit get an equal share and end in three dots. Below 80 bytes each, all go without their text, and it says how many events did not fit."
- id: ontic.events.mcpd
  priority: must
  statement: "Adapters read through mcpd, which holds the logins of this machine: `GET /ontic/events/probe` names its mounts and `POST /ontic/events/read` answers a page of one listed read. Neither writes or asks a person. A ready mount is a login, with the workspace mcpd names. One that is not ready is listed with the reason and cannot be subscribed to. One whose mcpd lacks a read that an adapter needs can be used, and carries a note that says what is missing until mcpd is updated. Without mcpd there are no logins. Then `missing/1` says whether mcpd does not answer or has no mount of the service, and each sentence, as for a mount that is not ready, names the step that helps. A read that needs a sign-in fails with that sentence and keeps its cursor, and a limit waits as long as the service says. A page of another workspace than the subscription's is refused. While a project is watched, so is every page read as somebody else than when the first watch began, or that does not say as whom. The error says what helps: the owner turns the login off and on in Services, and the first watch after that notes anew whose it is. An mcpd that cannot read a project refuses the watch, and the subscriptions stay as they are. A service is offered once mcpd has shown a mount of it. Until then asking looks again in the background, at most every 10 minutes, or every minute while mcpd does not answer."
- id: ontic.events.linked
  priority: must
  statement: "A login of a linked machine can wake a place here (`Ontic.Events.Linked`). The place's machine holds the subscription and decides. The machine with the login knows only the other machine's name and, for each subscription, an id that says nothing with its kinds and resources. Words, people and threads of the filter stay with the place. A subscription has a new id each time it starts. Every 60 seconds the place's machine sends all its wishes for a login with the events it has, and gets those that still wait, 20 at a time. It asks over a connection that is open already, its own or the stream the other one holds here (ontic.platform.open_line). The machine with the login puts an event that fits a wish into `peer_event_outbox` in the transaction of its page, apart from the messages of agents. The event stays there until the other machine names it as one it has, and that one saves this list together with the event and the message to its place. So a lost answer, a restart or a long sleep on either side loses nothing, and the event's key lets nothing in twice. An event goes only for the wishes that were past their silent start when it came, and one whose wishes ended or changed is thrown away. The text goes along at most 4,000 bytes, with its secrets taken out, that of an outside author only when the wish looks for words or the place's machine has the switch for such text on (req outside_text), which each question says anew. The link's domains count on both sides at each question, and a login answers only for its own domain. A wish over a link counts as an agent's, so no direct message is heard. A machine that is away, runs an older Ontic, has the login not connected or no link for the domain is named as the source's error, and the next question asks again. Turned off and on again there, the subscription starts silent. When the last subscription ends, the other machine is told. One that did not ask for 14 days loses its wishes and what waited. The owner can subscribe an agent of a linked machine from the machine with the login: `POST /peer/v1/operator/threads/:slug/events` makes it over there, for an agent of a domain the link serves. The other way round the page of the place's machine offers the logins that linked machines have connected (`Events.linked_sources/0`), each with its machine, its filters and whether it includes direct messages. Its places are not listed over the link."
- id: ontic.events.along
  priority: must
  statement: "The subscriptions of a thread that moves to another machine go with it (`Ontic.Events.Along`). They are made there in the transaction that makes the thread, each with its id, filter, maker, times and state, and the login stays on its machine. One that the owner made for direct messages stays the owner's and still needs the switch on the machine with the login. The old ones end once the thread is linked to the new one, and a move that fails touches none. A subscription takes its wish along, and a wish that goes on from an active one of the same login starts without the silent start, so nothing in between is missed. When the old machine has the login, it writes the wish for the new one in the transaction that ends the old one. When a linked machine has it, the old one asks once more and ends with that answer, and the wish stays there a minute longer. What the old one heard and did not tell goes on to the new thread (ontic.runtime.session.req.wake_follows). In the seconds in which both hear, an event can come twice. If the machine with the login does not know the wish, the new one starts silent and its source names the time it may have missed (req gap). Work for a personal thread goes along only over a link that serves both domains. An older Ontic on the other side makes none, and the old ones end."
- id: ontic.events.home
  priority: must
  statement: "A login can be kept by another machine than the one that has it (`Ontic.Events.Home`). That machine has the cursor, the events seen and the wishes, and needs no login of its own. It asks a machine with the login for each read, and it alone saves, only if nothing moved the source since the question. The machine with the login never reads it by its own clock. It answers a question of the one machine that it was given to, for a login that is connected there, in the domain of the key or of the open line, with the same answer for a login that is not there, off, of the other domain or not given. It reads at most some seconds, as the person the question names, takes secrets out of the texts and gives of an event that nobody wants the key alone. With one that is wanted go its places and the marks of its adapter, a direct message, an own post or a kind to ask for, since the other machine matches it again. The text of an outside author goes along only when a place looks for words or tells it. A direct message goes only while the login's own switch is on. A cursor it did not give out last begins anew without page marks and looked-up names (`c:Provider.restart/1`), and the keys take out what comes twice. A stage copy answers neither question. `Home.give/2` offers a login with its cursor, the keys of the last day and all wishes for it. Until the offer is known to have arrived the login is read as before, and it is offered again with each read. Once one arrived, a refusal of another one changes nothing. Then its places go on at the other machine with their id, state and history, a linked machine first gets what still waited for it and then hears where to ask, and nothing is missed or told twice. A login is not given away while a machine watches a whole project through it, or when its service does not say who is signed in. A watch here that brings its work to a personal place goes on also over a link for work alone: the login and the place are both here, the wish does not say that it crosses, and this machine checks before each message that it serves both (req crossing). A place on a third machine needs a link for both. A thread that moves (req along) names the machine that keeps the login, and one that comes with a login given away here hears it there. `Home.take_back/1` asks for it back. Another machine that has the login reads on for the one that keeps it, and the places here listen on there. The last one gets its cursor, keys and wishes with an offer, as it gave them. Turned off, or taken back from a machine that lost it, the places here come back and start silent. A second machine whose login is the same person's joins the first, and another person's is refused. The login of the machine that keeps it can be one of them, and turned off there the others read on. A login that nobody gave away is read by its own machine as before, with no question over a link."
- id: ontic.events.lead
  priority: must
  statement: "With two or more machines that have a login kept here (req home), one reads and the others stand by (`Ontic.Events.Lead`). While the login is wanted, the machine that keeps it asks each of them every 15 seconds whether it is there, which asks nothing of the service. It counts questions without an answer. A question that comes more than 30 seconds after the last one, or the first since this Ontic started, starts the count again. A machine that says its login is off or not for this one counts as one that did not answer. After four in a row another machine reads, but only one that answers now, is signed in as the same person and is shown every place that is wanted. When none is, nothing changes. A read that says the login needs a sign-in is asked once more, and then another machine reads. When each one needs a sign-in, one sentence names them. A pause that the service asked for goes along with the login, and an error of the service moves nothing. The machine that should read (`preferred`, the one the login came from first) gets it back once it answered for ten minutes without a gap and its login is ready. The owner can pick another one, which then should read and stays. A change goes on from the cursor, without what only the login before could use, and a read that began before the change saves nothing, so no event is lost or told twice. A login that cannot be read is asked at its service once a minute at most. Each change is kept for 30 days with its reason, and so is the time in which no machine could read. With one machine there is no such question and no such job."
- id: ontic.events.crossing
  priority: must
  statement: "A work login may wake a personal chat or thread when the owner points it there (`crossing` of `subscribe/3`), and never the other way round. The page warns first that work messages will reach a personal agent, and subscribes only once the owner confirmed that. An agent that asks is refused with a sentence that names the owner, and it cannot change the filter of such a subscription, only silence or end it. It needs a machine that serves both domains (`Ontic.Instances.local_domains/0`). For a login of a linked machine the link has to serve both too, as each side lists it: the wish says that it crosses, and the machine with the login drops it otherwise and says why. A login that is here and only kept by the linked machine (req home) needs no such link, and its wish says nothing of it. This is looked up as the domain is, before each read, match and message (req ends), and the subscription ends with that reason when it is no longer so. The switches for outside text and direct messages count as for every subscription."
- id: ontic.events.echoes
  priority: must
  statement: "A post that the login itself wrote for an agent wakes nobody. The adapter marks it (`echo?`), and Ontic keeps its key alone and counts it once for each active subscription whose filter it fits (`echoes`), from its last start on. The drawer and `events.list` say the number. The machine with a login counts for the wishes of others by kinds and places alone, so a place shows that number only when its filter has nothing else."
  stability: evolving
- id: ontic.events.gap
  priority: must
  statement: "A read goes on from its cursor, so a login that failed for days loses nothing that its service still has. But a linked machine forgets who listens after two weeks without a question, or when its login is turned off. Then the place's machine keeps the time from the last answer it got (`gap_since`) to the first new start (`gap_until`), and the source, the drawer and `events.list` say that something may be missing between them, for a week after it."
  stability: evolving
- id: ontic.events.sentry
  priority: must
  statement: "`Ontic.Events.Sentry` tells of an issue that is new (`issue.created`) and one that came back (`issue.regressed`), with its project, short id, time and link. It serves Work alone. Its title is outside text: text_any can look in it, and a message holds it only with the switch for outside text on. It reads the newest issues down to 2 minutes before the newest one of the last read and knows those it has told, also after Ontic forgot them. Then it reads all issues that are regressed. One that was not among them at the last read has come back, once for each time. Only Sentry's own times are compared, so its clock may be off. The projects one can pick are those of its newest issues, and the drawer says so."
- id: ontic.events.states
  priority: must
  statement: "Besides events an adapter's page can carry states: how something stands now, of which only the newest counts. A state is no event: it makes no record, no match and no wake, and no agent can subscribe to one. Only the watch of a project wishes for states (ontic.sentry.setup), of one place, with the number of its ownership (`home_gen`) and of the watch (`wish_gen`). `Linked.put_states!/3` saves them into `peer_event_outbox` in the transaction of the page, and hands those for a watch of this machine to it in the same transaction. Each gets the next number of the source (`obs`), and they go out in that order. A new one takes the place of the one that waits for the same subject, and keeps that its issue came back. The first `place.state` of a watch is `initial`: nothing takes its place, and it goes only when the other machine names it, or with the wish. The reader's count goes up to the last number the other machine says it took, so a restored reader never counts backwards. One machine holds a project, whatever environment. Its name comes from the connection, never from the request, and `events/check` and `events/read` both refuse another one until it comes with a higher `home_gen`. The holder outlives its wishes. Text never goes along, whatever the switch for outside text says. Without a watch no request, job or query is added."
- id: ontic.events.sentry_states
  priority: must
  statement: "`Ontic.Events.Sentry.Places` reads a watched project after the events of each read, only while a watch wishes for it. A place is a project's number and one environment. A name is looked up once, and an issue has to be one of the project before its releases are asked for. `issue.state` tells of each issue whose last event is not older than two minutes before the newest one of the last read, once for each change, 5 pages in one read, and the next read goes on from there. `place.state` holds the newest issues, the last event, since when it was read without a gap and at most 30 releases. It comes first for a new watch, then every 10 minutes and with each new issue. `issue.proof` holds the events of one issue for each release and those without one, for 10 issues in one read, at most every 5 minutes while an issue moves, else each hour. It says from when on it shows every release, and is complete only when it could read them all. After a whole read that found no issue, the next one goes down to the end, however late it comes. A state is at most 6 KiB: the oldest releases go first, and the state says when any release that Sentry has is missing. An issue without the time it began, or with a time or number that cannot be read, is left out and named as the source's error, and everything else is read on. When none says when it began, there is no baseline. An issue has no proof while a release of it cannot be read. Without a query Sentry leaves filtered empty, and the count is the one on top, which is that of the environment. The age of an issue is its lifetime.firstSeen, since Sentry cuts the other one to 90 days. What has no release counts once, though Sentry gives it as a row without a value too. A project that the login may not read is an error with its number, and no state. An issue of another project is dropped. No title, message, culprit or person is in a state, and a release, type or file only when it fits its pattern. A place that cannot be read is the source's error, and everything else is read on. `Ontic.Sentry.Place` says what the watching machine makes of them: a state of another watch or place, or with a number it had, changes nothing. The first baseline stays, and an issue is new when it came after it."
- id: ontic.events.slack
  priority: must
  statement: "`Ontic.Events.Slack` tells of a new message (`message.created`) and a new reply (`reply.created`) in the channels a subscription names, by name or by Slack's link, with the author, the time of the thread's first message as subject and a link. It serves Work alone. A wish without a channel, or for one Slack does not show to the login, is refused. One read takes the newest 200 messages of a channel, further back only while all are new, and then the threads with a new reply. A thread whose first message is older is followed for 7 days after its last reply, the 25 latest in each channel, five in a read. One that a subscription names in subjects is asked for in each read. Only Slack's times are compared. A page is one step, so a limit of Slack loses nothing, and no text stays in the cursor. The author is a member unless Slack says guest, bot, app or another workspace, and only a member's text is told. Agents post with the owner's login, so from that login only what a person typed in one of Slack's apps is told: mcpd says of each message whether it has the mark Slack gives those, and without it, or with a bot's id, it counts as an agent's. A message sent with a file can lack the mark, and the drawer that subscribes an agent says so. An edit (`message.edited`) is told only to a filter that names that kind (`asked_only?`), once for each edit, with the text as it reads now: of the newest 200 messages of a channel, not of replies. A message that was edited before its first read is told as new alone. The drawer names these limits and those of old threads. Joins and topic changes are not told. A channel that is gone is named in the source's error, and the others are read on."
- id: ontic.events.slack_direct
  priority: must
  statement: "A direct or group message is heard only by a subscription that the owner made. An agent that asks for one is refused with a sentence that says who can turn it on. A subscription names one conversation, or all with the resource `@direct`, which stands alone. That one needs the switch Include DMs of the login (`Events.include_direct/2`, in Settings, off at first), and so does each direct message over a link: the machine with the login gives them only to a wish of the owner, while its own switch is on. Slack does not say which conversation has news, so each read takes the 10 that spoke last within a day and 10 of the others in turns, each from the time of the first read of all. With 200 conversations a message in a quiet one is told within 20 reads. The list of conversations is read again every 10 minutes, and a new one comes first. Threads whose first message is not on the newest page are not followed there. Off, a read that runs saves nothing, what waits for such a subscription is dropped, here and for linked machines, and it stays. On again it starts silent, also at once while another subscription keeps the login read."
- id: ontic.events.jira
  priority: must
  statement: "`Ontic.Events.Jira` tells of a new issue (`issue.created`), a new status (`issue.moved`), a new comment (`comment.created`) and, only to a filter that names that kind, any other change (`issue.changed`), such as a new assignee or label. It is one event for each entry of an issue's history and each comment, with the issue's key as subject, the author's name and a link. It only reads, and serves Work alone. A subscription names a project, a saved filter or an issue, by key, number or link, and nobody types a query: only a key or a number goes into the search. An issue in subjects with no place counts as the place. One that Jira does not show to the login is refused. A read asks each place for its issues, the last changed first, down to 2 minutes before the newest one of the last read, and then reads the changes and comments of those that changed, a request a step. An issue that stands as it did costs nothing more. Before it tells, each saved filter is asked which of the changed issues it holds, so an event names every place it is in and is told once. The first read of a place is silent. Jira answers a search in a place that is gone with nothing, so an empty place is looked up, at most once an hour, and one that is gone is named in the source's error while the others are read on. Who has an Atlassian account counts as a member, customers and apps as from outside. A comment for a role or group, and an internal note of a service desk, bring the facts and the link and never the text. Nobody can look for words in them, so they fit a filter that does (`withheld?`), and the message says that the text was not read (Ontic.Events.Message.unread/1). Agents write with the owner's login: from that login only what mcpd says it did not write is told, and the rest is an echo (req echoes). With an mcpd that does not say so all of it counts as an agent's, and Services says that mcpd needs an update. While mcpd does not say whose login it is, only what it marks as its own is an echo, so nothing that other people write is dropped, and each read asks again. Edited comments, deleted issues and an issue that leaves a filter are not told, and the drawer that subscribes an agent says the first two. No text stays in the cursor."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.events.source
    - ontic.events.failing_login
    - ontic.events.connect
    - ontic.events.subscribe
    - ontic.events.silent_start
    - ontic.events.pause
    - ontic.events.update
    - ontic.events.filter
    - ontic.events.records
    - ontic.events.once
    - ontic.events.one_read
    - ontic.events.ends
    - ontic.events.off
    - ontic.events.group
    - ontic.events.digest
    - ontic.events.wake
    - ontic.events.changed
    - ontic.events.outside_text
    - ontic.events.mcpd
    - ontic.events.linked
    - ontic.events.home
    - ontic.events.lead
    - ontic.events.sentry
    - ontic.events.states
    - ontic.events.sentry_states
    - ontic.events.slack
    - ontic.events.slack_direct
    - ontic.events.jira
    - ontic.events.crossing
    - ontic.events.along
    - ontic.events.echoes
    - ontic.events.gap
```
