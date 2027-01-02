---
id: ontic.decision.peer_ui_embed
status: accepted
date: 2026-12-31
affects:
  - ontic.access
  - ontic.platform
  - ontic.web.shell
  - ontic.web.project
  - ontic.studio
  - ontic.backfill
---

# A setup page of a linked machine opens inside Ontic here

Settings, Safety, Services, Domains and spaces, Updates, the tabs of Instances, Evals, and the Board and the Backfill of a project run this way. The rest of the order below does not yet.

## Context

ontic.decision.linked_views_tier1 says which pages are the setup of one machine, and that a link for the whole machine reaches them through one embed. This record says how the embed works and which links get it.

The examples call the machine in front of the owner "here" and the one whose page is shown "annex".

## Decision

### Which links

annex shows its pages here only when both of these hold:

- Its entry for this machine in `peers.json` has `whole_machine` (ontic.decision.one_shared_project).
- The link hides nothing of annex. A setup page names every login and project, and nothing in it is filtered. A link for one domain can manage annex while annex holds things of the other one, and such a link does not get the page.

A page of a personal or mixed machine never opens on a machine for work alone. The second condition covers that for a link with one domain. A link can have both domains ticked, so each request also says which domains this machine serves. annex refuses when that is work alone and annex serves more.

The other direction is open. The owner can change the settings of a machine for work alone from a personal or mixed one.

annex checks this on every request, and every 15 seconds for an open socket. A link with the share level `full` and no flag gets nothing. This machine does not offer what annex would refuse.

### The way

1. The owner opens `/instances/annex/setup/settings`. It is a page of this Ontic with its rail, the name of the machine and one frame.
2. The frame loads `/peer-ui/annex/settings` from this Ontic. So it has the same address and the same sign-in here, on the phone too.
3. This Ontic checks the owner's sign-in and passes the request to `/peer/v1/page/settings` on annex, through the tunnel of the link and with its operator key.
4. annex answers with the page it has for itself, without rail, tab bar, search and the sheets of the shell. Toasts stay.

annex has an endpoint of its own for this, with a router that knows the setup pages and nothing else. It opens no port. The agent endpoint hands requests to it after the check of the key. That endpoint tells a page that it is in a frame, so no `?embed=1` has to follow each link.

`/peer-ui` opened outside a frame leads to the page around it.

### Prefix

In Phoenix a prefix belongs to an endpoint, and `~p` takes the endpoint it was compiled with. A prefix for one request does not reach the links of a page. So:

- The new endpoint has `/peer-ui/<name of annex>` as its path. LiveView then finds its routes under it.
- `~p` asks one small module for paths. It answers with the prefix in a process that serves the new endpoint, and as today in every other one.
- `app.js` reads the prefix from the page for its sockets and for `/up`.

A path written as a plain string gets no prefix there. The function for links below adds it.

### Live socket and uploads

A page has two sockets, `/live` and `/live/uploads`. This Ontic accepts each one under the prefix, checks its origin and the owner's sign-in, and opens a second one to annex. It passes frame by frame and reads the next one only when the last one is written. So a slow tunnel slows an upload and fills no memory. When annex closes a socket, the browser gets the code that annex sent, and 1012 when the way there broke. On 1000 LiveView loads the page again, and what was typed would be lost. A file goes to annex and is never stored here.

They use connections of their own and do not wait behind the calls of the link.

### Assets

Styles, scripts and pictures come from annex under the prefix, so a page always runs with the script of its own release. Their names hold a digest, and the browser keeps them.

### Keys

The command that starts a saved MCP server can hold a key, and none crosses a link. In a frame its field is empty and says that it is saved. A page that shows a key elsewhere has to do the same.

### Links in the page

- A link to another setup page of annex stays in the frame, and the address of the page around it follows. Reload and Back work.
- A link to a daily view, such as a thread, opens the built-in page of this Ontic for annex.
- A page that lists all machines, such as Agents, opens here as it is.
- New agent, New project and Edit project open the list or the project they belong to.
- A link to anything else of annex stays in place and says "This opens on annex."
- A link to a website opens a new tab.

One function in `app.js` decides this, for a tap and for a move the server asks for. Inside a frame this Ontic never answers with one of its own pages, so a missed link cannot show this machine's thread as one of annex.

A framed page shows no third machine. The parts that list linked machines are left out. That holds for the links of annex too and for its messages to others that did not arrive. They stay on the page here that has them, and a link above the frame leads to it. One link is there, the one to the machine that shows the frame, since that names no third machine: the card of annex has a row for it, and `/instances?link=open` opens its sheet. The sheet leaves out what would cut the way that the owner came on: the name, the key, the domains, the right to connect, the right to manage annex, and Unlink. A save from there keeps those as they are. Two more stay, since annex makes the choice for itself: on which machine the runs of an experiment go, and which old sessions a backfill reads, also those on machines linked to annex.

The address of the page around the frame has the query of the page in it, so a view or an open sheet is there after a reload.

Text typed in the frame is asked about before it is lost, also when the owner taps beside the frame or goes back. The guard of the page around the frame looks into it.

The page around the frame takes its title from the page in it. When the Ontic of annex does not have a page yet, its Settings open. Evals, the Board and the Backfill still have their copies here, so those open instead.

### A tab of a project

A tab has no address of its own on annex, so the frame gets one, such as `/projects/garden/board`. That page draws the tab and nothing else of the project, with the parts the project's page draws it with. This Ontic draws the name of the project, the machine and the tabs around it. The other tabs lead to the page of the project here.

A project can be on both machines. The page around the frame then says whose board or backfill it shows and leads to the one here. It has no tabs, since they would open the project of this machine.

A project that annex does not have gets one sentence and the way to the projects. One with a handover has its backfill on the Handover tab, so the frame leads to that tab here.

A backfill reads much. Each button that starts one, or an import, names annex.

Neither the Board nor Backfill has an upload. Upload files is in the menu of the project's page and stays there.

### What the page tells annex

The frame has the address of this Ontic, so the script of annex could read what this browser keeps for it: questions the owner asked, open threads, the project of the sidebar. A page sends some of that when it connects. On a machine for work alone, something personal could land that way. So a page with a prefix sends only the time zone, the clock and the size of the window, and reads no kept drafts.

### Token

annex signs a token that names the link and the time. The browser holds it as a cookie that no script can read, only for `/peer-ui/annex`. It is also the session of the framed page.

- **Start.** The first page gets it. The request needs the operator key, the conditions above and the owner's sign-in here.
- **Life.** 15 minutes. This Ontic has it renewed before it opens a socket of the page. So a page that was closed off for longer than that goes on with what was typed, and nothing has to run while it is open. annex renews it only for the link it was made for.
- **End.** It is worth nothing without the operator key of the same link. Sign-out here closes the sockets at once. When annex takes the flag away or removes the link, the next request is refused and an open socket closes within 15 seconds.

Beside it this Ontic passes only the choice of the theme to annex, and takes no other cookie from it. annex makes no sign-in of the owner for it.

### When annex goes away

The page around the frame says what happened, since it still runs. The frame tells it when its socket goes and comes, as the state of the link follows only later. The frame shows no banner of its own.

- **Asleep, restarting or no network.** "annex does not answer. It opens again by itself." The frame stays, dimmed and closed to taps, with what was typed. When annex is back, it connects again.
- **Away from the start.** "annex does not answer." and Try again, with no frame. It opens once annex is back.
- **The flag is gone.** "This machine does not manage all of annex, so its setup pages open only there." The frame goes.
- **An older Ontic there.** "Update annex to open its settings here." `Ontic.Fleet.Protocol` gets a step for it.

### A machine that only connects in

It does not work there. What annex holds open to this machine carries single reads, and a page needs a socket in both directions. The page says "annex only connects to this machine, so its setup pages do not open here. Open them on annex."

### When the owner wants none in here

Settings, Safety has a switch, Linked setup pages open in here. It is on until the owner turns it off. Off, this Ontic carries nothing below `/peer-ui`, an open frame goes at once, and its sockets close. The page around it then offers the page on annex in a new tab, when annex said an address, and says to open it there when it did not. What has a copy here opens as that copy.

### Order

1. Settings. A copy of it exists here to compare with.
2. Its neighbours: logins of services, updates and domains.
3. The tabs of Instances: Profiles and models, Harnesses and MCP, Skills, and the card of the machine. The card has the GitHub accounts, whose sheet signs in the command line login of GitHub, and the weight. It is the only such form, so none needs an address of its own.
4. Studio.
5. The board mirror. It is a tab of a project and needs one too. The frame shows that tab and nothing else of the project.
6. Backfill, in the same way.

A copy of such a page here goes only once the page works in the frame in a real build. A link that does not get the frame keeps the copy.

Look and shortcuts stay out. They are about the screen in front of the owner.

## Decided against

- **An address of its own for the frame**, as Open preview has. It needs no prefix. But it works only at localhost, so never on the phone, and Safari and the Mac app keep no cookies for a frame of another address.
- **Changing the links in the answer on the way.** This Ontic would have to read the HTML and every message of the socket, for each release of annex.
- **The browser port of annex.** The key of the link opens only the agent port, and annex would need a sign-in of the owner.
- **The embed for every link, with parts hidden.** Every setup page would need a filter, and one that is missing shows a login of the other domain.
- **Carrying a socket over the connection that annex opened.** It is a second transport with its own flow control, for pages that somebody opens once a month.

## Consequences

The page looks as in the release of annex, and not as in the one here.

The Mac app was not part of the trial. WebKit is its engine, but the app itself still has to show such a page.

The script of annex runs with the address of this Ontic, so it could do here what the owner can. The owner's machines trust each other. This record adds no wall between them, and the owner can turn the frames off.

Confirmed 2027-01-02: the owner ruled again that all their machines trust each other, so the frame stays as it is.
