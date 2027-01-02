---
id: ontic.decision.fact_sync
status: accepted
date: 2026-12-30
affects:
  - ontic.ontology
  - ontic.platform
  - ontic.domains
---

# The facts of a shared project are the same on all linked machines

## Context

ontic.decision.linked_recall asks the linked machines when a question comes up and copies nothing. It put off keeping the memories in sync until we saw whether asking is enough. It is not enough, for three reasons:

- A machine that sleeps answers nothing, and often it is the one that knows most.
- The list an agent reads when it starts comes from this machine alone. Nobody asks a question there, so nobody asks the other machines.
- Moving a project's lead to another machine meant carrying its facts over by hand. What the owner had confirmed and where a fact came from were lost on the way.

This replaces the point of linked_recall that says nothing is copied. The rest of it stands: recall still asks, one domain, one second, one block for each machine.

## Decision

**All facts of a project travel.** Standing and ended, confirmed or not, with their sources, derivations and state. A fact that ended has to travel too, or the other machine would keep telling it.

**A fact keeps its id and its text.** It keeps its ref too, unless another fact has that ref on the other machine. So programs compare by id, and only people and agents read refs.

**Counters decide, not clocks.** A fact counts the changes to its life and those to its review. The higher count wins, each for itself. At a tie, ended wins over standing and confirmed over unreviewed. The result is the same in any order and when a row comes twice.

**One statement written on two machines becomes one.** The older id stays. The newer one ends as merged into it and is kept, so a citation of it still opens.

**A thing is found by its name.** Two things of one machine never become one because one of them also goes by the other's name. Another name leads to a thing only when nothing else has it on the machine it comes from, or when somebody merged the two here.

**A merge never takes a statement away.** The sync ends the newer of two equal facts. When a person ended the older one instead, both would have ended, each as merged into the other. Then the newer one stands again.

**A merge of two things is a state, not a message.** It has a count like a fact's life, so a merge and its take back end the same on every machine in any order. Machines know a thing by its kind and name, since each has its own id for it. Each machine merges for itself, which moves also the facts that only it holds. A fact travels with the name it was written with. Without that, a fact that a third machine got after the merge would stay with the wrong thing after a take back.

**Machines compare before they send.** A project has 256 digests over the marks of its facts. Only where they differ are ids compared, and only what differs is sent. There is no cursor that could miss a row, and the first run is the same as every later one.

**An import is quiet.** It opens no card, asks nothing and wakes nobody. Two values that disagree are recorded as a conflict, and an answer on one machine closes it on the others.

**Reading is the permission.** Facts cross a link when each machine lets the other one read threads and memory. Whether the other machine may call here does not count: the machine that opened the link moves the facts both ways, and the other one calls nobody. At first both were asked for, and a machine that may read everything but call nothing got no facts, with no word about it. Now the page of a project says when a link lets no facts through.

Confirmed 2027-01-02: the owner ruled that all their machines trust each other. So this permission also lets the other machine add and end facts here, and the box in the link's sheet now says so.

**The owner can make linked facts wait.** Since 2027-01-02 Settings, Safety has a switch, Linked facts count as confirmed. It is on until they turn it off, and then all stays as above. Off, what they confirmed on another machine reads unreviewed here, and no machine ends a fact that they confirmed here, changes its dates or qualifiers, or replaces a decision that they confirmed here. All of it waits for their review, without a card. This machine keeps what the other one said and compares with that. If it compared with what counts here, the two would never agree and would send the fact again in every run.

**What must stay home stays.** A project travels only over a link with its domain, and only a domain that both machines have in their link. A run asks for those first, so the other machine never hears the name of a project it may not have. Facts without a project, facts about a node of another domain and facts the secret scan stops do not leave.

**recall leaves out what is held here.** A linked machine names the fact behind each sentence. A sentence whose fact this machine holds in the project is not told a second time, also when it ended here or was merged into another. What the other machine learned a moment ago, or keeps home, still comes as its block.

## What we learned

- **Equal counts do not mean equal facts.** Two machines that each change a fact once have the same counts and different facts. The mark therefore covers the whole state, not the counts.
- **A ref can be taken.** Refs are short, so two machines can give one ref to two facts. The fact that comes second gets a new one. A match by ref could then hide a sentence that nobody holds here.
- **A refusal must be remembered.** Without that, a fact one machine cannot take is sent again in every run. It is remembered for a day or until the fact changes.
- **One bad row must not stop the others.** When the database refuses a batch, each of its facts goes in alone.
- **A statement can stand in another project here.** It is refused and touches nothing, since moving it would change a project nobody asked about.
- **A fact needs its kinds.** A kind that was approved on one machine comes with the facts that use it.

## Decided against

- **The newest change by the clock wins.** Clocks of two machines differ, and a machine that slept would win or lose by chance.
- **A signed file that is carried over.** It is as old as its last export, goes one way and can only propose.
- **Making the owner approve what arrives.** The owner has already confirmed on one machine what is confirmed there, and nobody reads thousands of cards.
- **Ending the question to linked machines.** It still finds what has not arrived yet and what stays home.

## Consequences

Linked machines exchange facts by themselves (ontic.platform.fact_sync).

An agent starts with the same facts on each machine, and with those of a machine that is asleep. The start list keeps its order and its limit of 2,000 tokens, so more facts do not make it longer.

The state of a fact can differ between machines until they have compared again. For that time recall goes by what this machine holds.

Another name that somebody gives a thing does not travel by itself. A merge does.

A merge whose thing that stays is unknown on a machine waits there. Until that thing comes, the facts stand under the old name there.

The signed export of confirmed facts is gone with its routes and its file of grants. No machine had used it. Its tables stay empty until a later release drops them.

A machine with an older Ontic takes part in nothing of this. It is still asked, and what it says is told whole.
