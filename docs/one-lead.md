# One lead for a project on several machines

Each machine that runs Ontic has its own database, so two of them can each have a lead agent for the
same project. A small record in a private git repository says which machine leads.

## Set it up

1. Make an empty private repository that every machine can push to without a password prompt. The
   record names your machines and projects, so do not use a public one or one that a team reads.
2. On each machine add its address to `host.json`, beside the instance file, and restart Ontic:

   ```json
   { "lead_records": "git@github.com:you/ontic-leads.git" }
   ```

3. Open the project on the machine that should lead and press **Move lead here**. When the machines are
   linked, you can also press **Move lead to NAME** on another one, or on your phone.

A project is its code repository, so the machines may use different names for it. Ontic finds the
repository from the project's folder when nothing else names it. A project without a remote has no record.
Linked machines match it by its short name.

## The conversation that leads

Each project has one conversation that leads it, usually the main chat of its project manager. When you
lead a project from a thread, open that thread, then **More** (on a linked machine's thread **Session info**),
and pick **Make this the project's lead**. It keeps its conversation, and its machine leads the project from
then on. The project page, a move and a handover all go to that thread.

## What a move does

- The machine whose push git takes first leads. The other one says so and changes nothing.
- The old lead is asked to stop planning and to write a short handover. Its watches and routines from
  before the move pause. They go on when the lead comes back.
- The new lead starts from the board at once. The handover follows when the old machine is online, and
  the project page says while it is missing.
- Every other machine shows **Led on NAME**, and its chat button opens that lead. The project page lists the
  open threads of all linked machines. Work you start there by hand runs as always. The lead does not
  know about it.

Machines read the record every five minutes and when you open the project. When the repository cannot be
reached, the last record counts and nothing can be moved.

**Move lead to NAME** shows only while that machine is online, runs a build that can take the lead, and
has lead records. Otherwise the page says which of these is missing. **Move lead here** works while the
old machine is offline. That machine's lead stops when it is back and has read the record.
