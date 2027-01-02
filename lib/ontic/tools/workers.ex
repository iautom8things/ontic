defmodule Ontic.Tools.Workers do
  @moduledoc """
  The workers family (ontic.workers): `workers.start`, on a bw ticket or
  an ad-hoc brief (ontic.workers.prompt_workers), `workers.status`,
  `workers.stop` and `workers.message`, served over /mcp to a session
  whose agent version grants them, such as the Triage PM's `workers.*`.
  Each call goes through `Ontic.Workers` with the calling session as the
  actor and, for a start, as the worker session's parent.

  With `instance` naming another of the owner's machines, the call goes there
  instead through `Ontic.Fleet.AgentRpc` (ontic.tools.remote_workers),
  with this machine's agent key for the caller's domain, or the key of the other
  one when the peer or the worker is only there. A start that crosses is a
  caution first (`Ontic.Domains.Crossing`), and a message goes at once. Only the
  ticket reference goes to the peer when checking the destination domain.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Messages, Repo, Workers}
  alias Ontic.Context.LinkedBrief
  alias Ontic.Domains.Crossing
  alias Ontic.Fleet.{AgentRpc, RemoteNotify, Scheduler, Starters}
  alias Ontic.Fleet.Scheduler.Picks
  alias Ontic.Harness.Models
  alias Ontic.Messages.OneDomain
  alias Ontic.Projects.Project
  alias Ontic.Safety.AskFirst
  alias Ontic.Tools.Context
  alias Ontic.Workers.{Host, Machines}

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "workers.start",
        "Start a worker session on one bw ticket, or on an ad-hoc brief for a repo with no board or a one-off job: its own git worktree, the Worker template's definition, run by Ontic. Pass ticket_ref or prompt, never both. The ticket must be on a configured board. If the ticket needs #{Ontic.Identity.display_name()} to decide, review or grant access, apply the #{Ontic.Identity.board_label()} label. A prompt needs a repo or a project (default: your project's repo), and its worker goes by a new adhoc- ref the answer names. Harness, model, profile and effort default to the Worker template's and apply to this worker only. At most #{Workers.cap()} workers run at once; past that the worker queues and starts when a slot frees, and the answer says so. A ticket that already has a worker answers with that worker's state. A problem while its worktree was set up never stops it: the answer and the worker's first message name the problem. When the job needs a desktop app, the brief names cua-driver.",
        %{
          "board" =>
            str("The configured board path. Required when several boards share a ticket id."),
          "ticket_ref" => str("The bw ticket id, such as app-q02.21."),
          "prompt" => str("An ad-hoc brief, in place of a ticket. It is screened for secrets."),
          "repo" => str("For a prompt: a listed repo's key or checkout path."),
          "project" => str("For a prompt: a project's slug, whose repo the worker runs in."),
          "title" => str("For a prompt: what the worker's card and thread are called."),
          "from" =>
            str(
              "A branch on origin for the worker's own new branch to begin at, such as one another worker pushed. Default: the repo's default branch. A worktree that is there already is not reset, and the worker hears what it lacks."
            ),
          "name" =>
            str("For a prompt: a few words its adhoc- ref is made from. Default: the title."),
          "harness" => enum(~w(claude codex antigravity grok), "Default: the Worker template's."),
          "model" => str("Default: the Worker template's, or the harness's first model."),
          "profile" => str("Default: a login of the ticket's domain."),
          "effort" =>
            enum(
              Models.levels(),
              "One the worker's model takes. Default: the Worker template's."
            ),
          "instance" =>
            str(
              "Another of #{Ontic.Identity.display_name()}'s machines to start the worker on, by its peers.json name, such as laptop. Default: this one. notify: true also routes completion notices back when the remote worker finishes or goes idle."
            ),
          "notify" =>
            bool(
              "true tells you when a turn leaves the worker idle, its session ends or a queued start fails. Idle expiry does not repeat a turn notice. It wakes your session if it went idle. Use it instead of polling workers.status. Default: true."
            ),
          "pm_revision" =>
            str(
              "Current owner-accepted PM commitment revision when starting a protected project ticket on this machine. Not with another instance."
            )
        }
        |> Map.merge(Crossing.argument())
      ),
      tool(
        "workers.status",
        "Every worker that has not ended, in one call without arguments, then the number of ended ones with a line for each of the newest ten. Of each: ticket, project, session_id, state (queued, starting, running, waiting on you, idle, failed to start, ended_early, crashed, or ended with end_reason), harness, model, profile, the effort its start named, track stage (started, working, checks, pr_open, merged), last action, open holds with the minutes each has waited, PR number, setup_log tail, stderr_tail, and own cleanup. A live one also has started_at, turn_minutes, silent_minutes since anything came from it, in_call with its minutes, what runs in the background and last_words, the end of what it wrote. With ticket_ref also its branch and commit, whether origin has that commit (pushed) and the files that are not committed. A read: it starts and changes nothing.",
        %{
          "ticket_ref" => str("One worker's ticket or adhoc- ref. Default: every live worker."),
          "limit" =>
            int("List this many of the newest workers in full, ended ones too, at most 500."),
          "instance" =>
            str(
              "Another of #{Ontic.Identity.display_name()}'s machines to read, by its peers.json name. Default: this one, or for one worker the machine you started it on."
            )
        }
      ),
      tool(
        "workers.read",
        "Read a worker's live output tail, recent tool calls (with summarized arguments and output snippets), prose tail, crash stderr_tail, and worktree setup_log. Works while the worker is starting or running (even before its first transcript flush) and after it crashes or fails to start. A read: it starts and changes nothing.",
        %{
          "ticket_ref" => str("The worker's bw ticket id or adhoc- ref."),
          "lines" =>
            int(
              "Maximum number of recent events or tool calls to return. Default 40, at most 200."
            ),
          "instance" =>
            str(
              "Another of #{Ontic.Identity.display_name()}'s machines to read, by its peers.json name. Default: this one, or the machine you started the worker on."
            )
        },
        ["ticket_ref"]
      ),
      tool(
        "workers.stop",
        "Stop a worker. A live one's session ends, and its worktree and branch stay as they are. A queued one leaves the queue. One whose session already ended, crashed or hit its quota is marked stopped and leaves the sidebar. When a linked machine does not answer, Ontic keeps the stop of a worker you started there and sends it once that machine is back.",
        %{
          "ticket_ref" => str("The worker's bw ticket id or adhoc- ref."),
          "instance" =>
            str(
              "The machine the worker runs on. Default: this one, or the machine you started the worker on."
            )
        },
        ["ticket_ref"]
      ),
      tool(
        "workers.message",
        "Send a running worker a message. It is delivered at once between turns, or queued: Claude and Codex read it at their next step, others when the running turn ends.",
        %{
          "ticket_ref" => str("The worker's bw ticket id or adhoc- ref."),
          "text" => str("What to tell the worker."),
          "instance" =>
            str(
              "The machine the worker runs on. Default: this one, or the machine you started the worker on."
            )
        },
        ["ticket_ref", "text"]
      ),
      tool(
        "workers.propose",
        "Project PMs only. Offer the owner an Accept card for one current project ticket. This never approves or starts work. Answer conditional or unclear requests in chat and offer a card when the ticket is clear.",
        %{
          "ticket_ref" => str("Exact ticket id."),
          "outcome" => str("What completing this ticket will achieve.")
        },
        ["ticket_ref", "outcome"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("workers.propose", args, ctx) do
    Ontic.Workers.Proposal.offer(ctx, args["ticket_ref"], args["outcome"])
  end

  def call(tool, args, ctx) do
    route(tool, args, ctx)
  end

  defp route("workers.start", args, ctx) do
    here = Ontic.Instances.name()

    case optional(args, "instance") do
      nil -> unnamed(args, ctx)
      ^here -> start_here(args, ctx)
      instance -> "workers.start" |> remote(args, ctx, instance) |> also_on(args, instance, ctx)
    end
  end

  defp route(tool, args, ctx) do
    args = named(args)

    case optional(args, "instance") do
      nil ->
        elsewhere(tool, args, ctx)

      instance ->
        if instance == Ontic.Instances.name(),
          do: local(tool, args, ctx),
          else: remote(tool, args, ctx, instance)
    end
  end

  defp start_here(args, ctx),
    do: "workers.start" |> local(args, ctx) |> also_on(args, nil, ctx)

  ## A start that names no machine (ontic.workers.scheduler)

  # One that a linked machine never answered goes to that one again and nowhere else.
  defp unnamed(args, ctx) do
    host = Host.saved()

    case Enum.find(Machines.names(), &sent?(&1, args, ctx)) do
      nil ->
        by_host(host, args, ctx, [])

      ^host ->
        ask_host(host, args, ctx, [])

      name ->
        with {:next, why} <- place(name, args, ctx, "auto"),
             do: by_host(host, args, ctx, [{name, why}])
    end
  end

  # The Host saved for workers is asked before the scheduler (ontic.workers.host).
  defp by_host(nil, args, ctx, refused), do: choose(args, ctx, refused)

  defp by_host(host, args, ctx, refused) do
    if stays = stays(args, ctx) || work_stays(args, ctx) do
      args |> start_here(ctx) |> refused_by(refused) |> told(Host.stayed(host, stays))
    else
      case Host.away(host, domain(ctx), :agent) do
        nil -> ask_host(host, args, ctx, refused)
        why -> args |> choose(ctx, refused) |> told(Host.stayed(host, why))
      end
    end
  end

  defp ask_host(host, args, ctx, refused) do
    case place(host, args, ctx, "host") do
      {:next, why} ->
        choose(args, ctx, refused ++ [{host, why}], host)

      {:ok, %{"admission" => "accepted"} = body} ->
        {:ok, said(body, "Started on #{host}, the Host saved for workers.")}

      answer ->
        answer
    end
  end

  # A start here answers with atoms and one on a linked machine with strings.
  defp told({:ok, %{"ticket" => _} = body}, line),
    do: {:ok, Map.update(body, "message", line, &"#{&1} #{line}")}

  defp told({:ok, body}, line), do: {:ok, Map.update(body, :message, line, &"#{&1} #{line}")}
  defp told({:error, "" <> why}, line), do: {:error, "#{why} #{line}"}
  defp told(answer, _line), do: answer

  # `refused` holds {machine, why} for each one that was asked and did not take it.
  # `host` was asked as the Host just now, so it is not asked again.
  defp choose(args, ctx, refused, host \\ nil) do
    case linked_for(args, ctx, host) do
      [] ->
        args |> start_here(ctx) |> refused_by(refused)

      linked ->
        id = Ecto.UUID.generate()
        here = Machines.here()
        start = %{work: :heavy, how: :auto, stays: stays(args, ctx)}
        order = Picks.choose(id, here, linked, start)

        # Its ticket and its repo are read only when it would leave.
        order = if leaves?(order, here) and work_stays(args, ctx) != nil, do: [], else: order
        ask(order, id, here.name, args, ctx, refused)
    end
  end

  # None for a call that no linked machine can take. This one then says what is wrong with it.
  defp linked_for(args, ctx, host) do
    case remote_request("workers.start", args) do
      {:ok, _post, _path, _params, _carried} ->
        for machine <- Machines.linked(domain(ctx), :agent), machine.name != host, do: machine

      {:error, _why} ->
        []
    end
  end

  defp stays(args, ctx) do
    Scheduler.stays(%{
      sent_here?: Machines.sent_here?(ctx.session),
      approved?: optional(args, "pm_revision") != nil,
      crosses?: args["owner_agreed"] in [true, "true"]
    })
  end

  defp leaves?([{first, _why} | _], here), do: first != here.name

  defp work_stays(args, ctx) do
    begins = optional(args, "from")

    facts =
      if ref = optional(args, "ticket_ref") do
        facts = ctx |> caller() |> Machines.ticket(ref, optional(args, "board"), begins)
        # A ticket that is not found here has no domain. The machine that has it checks that.
        Map.put(facts, :crosses?, facts[:domain] not in [nil, domain(ctx)])
      else
        target = [repo: optional(args, "repo"), project: optional(args, "project")]
        ctx |> caller() |> Machines.brief(target, begins)
      end

    Scheduler.stays(facts)
  end

  # Busy or not fit there: the next one. No answer there ends it, since it may run.
  defp ask([{name, why} | rest], id, here, args, ctx, refused) when name != here do
    Picks.asks(id, name)

    case place(name, args, ctx, "auto") do
      {:next, no} ->
        ask(rest, id, here, args, ctx, List.keystore(refused, name, 0, {name, no}))

      {:ok, body} ->
        Picks.placed(id)
        {:ok, if(body["admission"] == "accepted", do: said(body, why), else: body)}

      {:error, _why} = unanswered ->
        unanswered
    end
  end

  defp ask(_here, id, here, args, ctx, refused) do
    Picks.asks(id, here)
    answer = start_here(args, ctx)
    if match?({:ok, _}, answer), do: Picks.placed(id), else: Picks.drop(id)
    refused_by(answer, refused)
  end

  # Who starts it can then name a machine that takes no work by itself.
  defp refused_by(answer, []), do: answer

  defp refused_by(answer, refused) do
    said =
      Enum.map_join(refused, " ", fn {name, why} ->
        "#{name} was asked first and did not take it: #{why || "it gave no reason."}"
      end)

    case answer do
      {:ok, body} -> {:ok, Map.update(body, :message, said, &"#{&1} #{said}")}
      {:error, "" <> why} -> {:error, "#{why} #{said}"}
      other -> other
    end
  end

  defp said(body, why), do: Map.update(body, "message", why, &"#{why} #{&1}")

  # It goes with the caller's own key and never again under the other domain's.
  # {:next, why} says that nothing runs there for this start.
  defp place(name, args, ctx, how) do
    with {:ok, params, peer} <- placed_params(name, args, ctx) do
      request = {:post, "/workers/start", params, nil}

      with {:ok, _body} = answer <-
             remote_start(ctx, peer, domain(ctx), request, notify(args["notify"]), how),
           do: also_on(answer, args, name, ctx)
    else
      {:error, why} -> {:next, why}
    end
  end

  defp sent?(name, args, ctx) do
    case placed_params(name, args, ctx) do
      {:ok, params, _peer} -> RemoteNotify.sent?(name, params, ctx.session)
      {:error, _why} -> false
    end
  end

  # The other machine does not know the project of the calling session.
  defp placed_params(name, args, ctx) do
    with {:ok, _post, _path, params, _carried} <- remote_request("workers.start", args),
         {:ok, peer} <- AgentRpc.peer(name) do
      project = params["prompt"] && !params["repo"] && caller(ctx).project
      params = if project, do: Map.put_new(params, "project", project.slug), else: params
      {:ok, Context.with_account(params, ctx, peer), peer}
    end
  end

  # `machine/ref` is a worker's full name, as the answer to its start gives it.
  defp named(args) do
    with nil <- optional(args, "instance"),
         [machine, ref] when machine != "" and ref != "" <-
           String.split(optional(args, "ticket_ref") || "", "/", parts: 2) do
      by_session(Map.merge(args, %{"instance" => machine, "ticket_ref" => ref}))
    else
      _plain -> by_session(args)
    end
  end

  # A worker's session id stands for its run on the machine that has the session. Another
  # machine can run the same ticket, so an id from here never becomes a ticket there.
  defp by_session(args) do
    here = Ontic.Instances.name()
    id = optional(args, "ticket_ref")

    with true <- optional(args, "instance") in [nil, here],
         "" <> _ = ref <- Workers.ref_of(id) do
      Map.merge(args, %{"ticket_ref" => ref, "instance" => here, "run_session" => id})
    else
      _ticket_or_there -> args
    end
  end

  defp session_id?(ref), do: match?({:ok, _id}, Ontic.UUID.cast_text(ref))

  # No machine named: a worker that runs here, else the last start of the two, here or
  # by this chat on a linked machine.
  defp elsewhere(tool, args, ctx) do
    ref = optional(args, "ticket_ref")
    peer = ref && (with_session(ref, ctx) || linked(ref, ctx.session))

    case peer && remote(tool, args, ctx, peer) do
      nil -> local(tool, args, ctx)
      {:ok, %{} = body} -> {:ok, Map.put_new(body, "instance", peer)}
      answer -> answer
    end
  end

  defp with_session(ref, ctx) do
    with {name, _worker} <- run_of(ref, ctx), do: name
  end

  defp run_of(ref, ctx) do
    if session_id?(ref), do: Workers.with_session_there(ref, Context.work?(ctx))
  end

  defp linked(ref, session) do
    worker = Workers.get(ref)

    here? =
      worker != nil and
        (worker.status in [:queued, :starting] or Workers.live_session(ref) != nil)

    unless here?,
      do: RemoteNotify.machine(ref, session, worker && (worker.started_at || worker.inserted_at))
  end

  # Nobody can stop a copy on a machine that sleeps, so whoever starts another hears of it.
  defp also_on({:ok, %{} = body} = answer, args, peer, ctx) do
    ref = optional(args, "ticket_ref")
    answered_there? = body[:instance] || body["instance"]

    case if(ref && !answered_there?, do: RemoteNotify.running_elsewhere(ref, peer, ctx.session)) do
      [_ | _] = machines ->
        key = if is_map_key(body, :ticket), do: :message, else: "message"

        note =
          "#{ref} was also started on #{Enum.join(machines, " and ")}, and this machine has not heard that it ended there."

        {:ok, Map.update(body, key, note, &"#{&1} #{note}")}

      _none ->
        answer
    end
  end

  defp also_on(answer, _args, _peer, _ctx), do: answer

  defp local("workers.start", args, ctx) do
    run = [
      pm_revision: optional(args, "pm_revision"),
      board: optional(args, "board"),
      harness: optional(args, "harness"),
      model: optional(args, "model"),
      profile: optional(args, "profile"),
      effort: optional(args, "effort"),
      from: optional(args, "from"),
      notify: notify(args["notify"])
    ]

    case {optional(args, "ticket_ref"), optional(args, "prompt")} do
      {nil, nil} ->
        {:error, "Pass ticket_ref for a bw ticket, or prompt for an ad-hoc brief."}

      {ref, nil} ->
        Workers.start(caller(ctx), ref, run)

      {nil, prompt} ->
        brief = for key <- ~w(repo project title name)a, do: {key, optional(args, "#{key}")}
        Workers.start_brief(caller(ctx), prompt, run ++ brief)

      {_ref, _prompt} ->
        {:error, "Pass ticket_ref or prompt, not both."}
    end
  end

  # A work session sees work workers and its own shared project (ontic.domains.req.scoped_reads).
  defp local("workers.status", args, ctx) do
    ref = optional(args, "ticket_ref")
    limit = integer(args, "limit")
    sees = [work_only: Context.work?(ctx), shared_project_id: ctx.shared_project_id]

    if ref || limit,
      do: {:ok, %{workers: Workers.status(ref, ctx.now, [{:limit, limit} | sees])}},
      else: {:ok, Workers.overview(ctx.now, sees)}
  end

  defp local("workers.read", args, ctx) do
    with {:ok, ref} <- required(args, "ticket_ref") do
      Workers.read(caller(ctx), ref,
        lines: integer(args, "lines"),
        now: ctx.now,
        work_only: Context.work?(ctx),
        shared_project_id: ctx.shared_project_id
      )
    end
  end

  defp local("workers.stop", args, ctx) do
    with {:ok, ref} <- required(args, "ticket_ref"),
         do: Workers.stop(caller(ctx), ref, session: args["run_session"])
  end

  defp local("workers.message", args, ctx) do
    with {:ok, ref} <- required(args, "ticket_ref"),
         {:ok, text} <- required(args, "text") do
      Workers.message(caller(ctx), ref, text, session: args["run_session"])
    end
  end

  ## Another machine

  # The key of the other domain reads for a personal session, and starts for a
  # thread whose owner agreed to cross (Ontic.Domains.Crossing).
  defp remote(tool, args, ctx, instance) do
    with {:ok, method, path, params, carried} <- remote_request(tool, args),
         {:ok, peer} <- AgentRpc.peer(instance),
         :ok <- begins_there(params["from"], peer.name),
         :ok <- session_there(params["ticket_ref"], peer.name),
         nil <- Workers.effort_refusal(peer.name, params["effort"]),
         {:ok, from} <- key_domain(ctx, peer) do
      params =
        if tool == "workers.start", do: Context.with_account(params, ctx, peer), else: params

      request = {method, path, params, carried}

      if tool == "workers.start",
        do: remote_start(ctx, peer, from, request, notify(args["notify"])),
        else: tool |> remote_call(ctx, peer, from, request) |> followed(tool, peer, params, ctx)
    else
      "" <> why -> {:error, why}
      error -> error
    end
  end

  # An older Ontic takes the id for a ticket it does not have, and says only that.
  defp session_there(ref, name) do
    if session_id?(ref) and Workers.finds_by_session?(name) == false do
      {:error,
       "#{name} runs an older Ontic that finds a worker only by its ticket, so nothing was done. Name the ticket, or update Ontic on #{name}."}
    else
      :ok
    end
  end

  # An older Ontic would drop the branch and start the work on the default one.
  defp begins_there(nil, _name), do: :ok

  defp begins_there(branch, name) do
    with :ok <- Workers.valid_from(branch) do
      case Workers.takes_starts?(name) do
        true ->
          :ok

        false ->
          {:error,
           "#{name} runs an older Ontic that cannot start a worker from a branch, so nothing started. Update it there, or start the worker on another machine."}

        nil ->
          {:error,
           "This machine has not heard from #{name} yet, so it cannot tell whether #{name} can start from a branch. Nothing started. Try again once it is online."}
      end
    end
  end

  # That machine connects here, so the message waits for its next fetch.
  defp remote_call("workers.message", ctx, %{enabled: false} = peer, _from, request) do
    {_method, _path, %{"ticket_ref" => ref, "text" => text}, _carried} = request
    name = peer.name

    case run_of(ref, ctx) do
      {^name, worker} ->
        Messages.send(ctx, "#{name}/#{worker["ref"]}", text, "messages.send")

      _none ->
        if session_id?(ref),
          do: {:error, "#{ref} has no worker."},
          else: Messages.send(ctx, "#{name}/#{ref}", text, "messages.send")
    end
  end

  defp remote_call("workers.message" = tool, ctx, peer, :personal, request) do
    {method, path, params, _carried} = request
    asked = Map.take(params, ["ticket_ref"])

    # Ask which key the worker requires before sending the message body.
    case AgentRpc.request(peer, :personal, method, path, asked, sender(ctx)) do
      {:cross_domain, target} when target in [:work, :personal] ->
        if target in peer.allowed_domains,
          do: remote_send(ctx, peer, target, request, tool, false),
          else: {:error, "The worker is in the #{target} domain."}

      {:error, _} = error ->
        error

      _ ->
        {:error, "The peer did not confirm the worker's domain."}
    end
  end

  defp remote_call(tool, ctx, peer, from, request),
    do: remote_send(ctx, peer, from, request, tool)

  # What a call means for the watch of the worker it was about.
  defp followed({:ok, body} = answer, "workers.message", peer, params, ctx) do
    RemoteNotify.expect_round(peer.name, body["ticket"] || params["ticket_ref"], ctx.session)
    answer
  end

  defp followed({:ok, body} = answer, "workers.stop", peer, params, ctx) do
    RemoteNotify.stopped(peer.name, body["ticket"] || params["ticket_ref"], ctx.session)
    answer
  end

  defp followed(answer, "workers.stop", peer, %{"ticket_ref" => named}, ctx) do
    {ref, run} = run_there(named, peer.name, ctx)

    if RemoteNotify.no_answer?(answer) and
         RemoteNotify.keep_stop(peer.name, ref, ctx.session, run) do
      {:ok,
       %{
         "ticket" => ref,
         "status" => "stop waits",
         "message" =>
           "#{peer.name} does not answer, so #{ref} may still run there. Ontic keeps your stop, sends it when #{peer.name} is back and tells you."
       }}
    else
      with {:unsure, why} <- answer, do: {:error, why}
    end
  end

  defp followed(answer, _tool, _peer, _params, _ctx), do: answer

  # The ticket of a session there and the starts of its run, as that machine last said.
  defp run_there(named, name, ctx) do
    case run_of(named, ctx) do
      {^name, worker} -> {worker["ref"], List.wrap(worker["start_ids"])}
      _ticket_or_unknown -> {named, nil}
    end
  end

  # A start gets an id before it leaves, so the machine that gets it twice runs it
  # once and can say later what became of it (ontic.workers.start_once). An older
  # machine is sent none. One not heard from yet gets it and is promised nothing.
  # With a `place` nobody named the machine (ontic.workers.admission), and {:next, why}
  # says that it did not take the work, so the next one may be asked.
  defp remote_start(ctx, peer, from, request, notify?, place \\ nil)

  defp remote_start(ctx, peer, from, request, notify?, place) do
    case keeps_ask(ctx, peer) do
      :ok -> start_there(ctx, peer, from, request, notify?, place)
      {:error, why} when place != nil -> {:next, why}
      refused -> refused
    end
  end

  defp keeps_ask(ctx, peer),
    do: if(AskFirst.keeps?(ctx.session), do: AskFirst.there(peer.name), else: :ok)

  defp start_there(ctx, peer, from, {method, path, params, carried}, notify?, place) do
    once? = Workers.takes_starts?(peer.name)

    opened =
      RemoteNotify.open(peer.name, params, ctx.session, new: once? != false, notify: notify?)

    params =
      case opened do
        {_new_or_again, watch} -> Map.put(params, "start_id", watch.start_id)
        nil -> params
      end

    # The row keeps no place, so a repeat finds it however it is sent.
    params = if place, do: Map.put(params, "place", place), else: params

    case {remote_send(ctx, peer, from, {method, path, params, carried}, "workers.start"), opened} do
      # It looked for the start's id before it said no, so nothing runs for this row.
      {{:ok, %{"admission" => no} = body}, opened} when no in ["busy", "ineligible"] ->
        with {_, watch} <- opened, do: RemoteNotify.refused(watch)
        {:next, body["message"]}

      {{:ok, %{} = body}, {_, watch}} ->
        watched? = RemoteNotify.started(watch, body)
        body = body |> replaced(peer) |> full_name(peer) |> Map.drop(["start_id", "start"])
        {:ok, if(notify?, do: Map.put(body, "notify", watched?), else: body)}

      {{:ok, %{} = body}, nil} when notify? ->
        ref = body["ticket"] || params["ticket_ref"]

        watched? =
          is_binary(ref) and
            match?(
              {:ok, _watch},
              RemoteNotify.register(peer.name, ref, ctx.session, body["status"])
            )

        {:ok, body |> full_name(peer) |> Map.put("notify", watched?)}

      {{:ok, %{} = body}, nil} ->
        {:ok, full_name(body, peer)}

      {{:unsure, _why}, {_, watch}} ->
        RemoteNotify.unanswered(watch)

        {:error,
         "#{peer.name} did not answer, so the work may have started there. Nothing else was started. Ontic keeps asking #{peer.name} and tells you. Until then the work goes by #{watch.ticket_ref}." <>
           if(once?, do: " The same call again starts no second worker.", else: "")}

      {{:unsure, why}, nil} ->
        {:error,
         "#{String.trim_trailing(why, ".")}. The work may have started there, and an older Ontic there cannot say. Look with workers_status(instance: \"#{peer.name}\") before you start it again."}

      # The first try of a start may still have arrived, so its row stays.
      {{:error, why} = refused, {:new, watch}} ->
        RemoteNotify.refused(watch)
        if place, do: {:next, why}, else: refused

      {{:error, _why} = refused, {:again, watch}} ->
        RemoteNotify.unanswered(watch)
        refused

      {answer, nil} ->
        answer
    end
  end

  defp replaced(%{"start" => "replaced"} = body, peer) do
    Map.put(
      body,
      "message",
      "This start already ran on #{peer.name}. A later start of #{body["ticket"]} took its place there, and this is that one's state. Nothing new started."
    )
  end

  defp replaced(body, _peer), do: body

  # The name the other worker tools take from here. It may run on a third machine.
  defp full_name(%{"ticket" => ref} = body, peer) when is_binary(ref),
    do: Map.put(body, "handle", "#{body["instance"] || peer.name}/#{ref}")

  defp full_name(body, _peer), do: body

  defp key_domain(ctx, peer) do
    key = hd(peer.allowed_domains)

    cond do
      domain(ctx) in peer.allowed_domains ->
        {:ok, domain(ctx)}

      domain(ctx) == :personal ->
        {:ok, key}

      true ->
        with :ok <- Crossing.check(ctx.session, key, "#{peer.name} runs only personal workers"),
             do: {:ok, key}
    end
  end

  defp remote_request("workers.start", args) do
    params =
      for key <-
            ~w(ticket_ref board prompt repo project title name harness model profile effort from),
          value = optional(args, key),
          into: %{},
          do: {key, value}

    cond do
      # That machine cannot check it, and it would start the work unasked if it were left out.
      optional(args, "pm_revision") ->
        {:error,
         "A pm_revision counts only on the machine that keeps it, so nothing was started. Start this ticket here, without instance."}

      Map.has_key?(params, "ticket_ref") == Map.has_key?(params, "prompt") ->
        {:error, "Pass ticket_ref for a bw ticket, or prompt for an ad-hoc brief, not both."}

      true ->
        {:ok, :post, "/workers/start", params, params["prompt"] || params["ticket_ref"]}
    end
  end

  defp remote_request("workers.status", args) do
    params = if ref = optional(args, "ticket_ref"), do: %{"ticket_ref" => ref}, else: %{}
    params = if limit = integer(args, "limit"), do: Map.put(params, "limit", limit), else: params
    {:ok, :get, "/workers/status", params, nil}
  end

  defp remote_request("workers.read", args) do
    with {:ok, ref} <- required(args, "ticket_ref") do
      params = %{"ticket_ref" => ref}

      params =
        if lines = integer(args, "lines"), do: Map.put(params, "lines", lines), else: params

      {:ok, :get, "/workers/read", params, nil}
    end
  end

  defp remote_request("workers.stop", args) do
    with {:ok, ref} <- required(args, "ticket_ref"),
         do: {:ok, :post, "/workers/stop", %{"ticket_ref" => ref}, nil}
  end

  defp remote_request("workers.message", args) do
    with {:ok, ref} <- required(args, "ticket_ref"),
         {:ok, text} <- required(args, "text"),
         do: {:ok, :post, "/workers/message", %{"ticket_ref" => ref, "text" => text}, text}
  end

  # When the peer says the worker is in the other domain, the call goes once more
  # with that domain's key.
  defp remote_send(ctx, peer, key_domain, request, tool, again? \\ true) do
    {method, path, params, carried} = request

    result =
      with {:ok, params} <- crossing(ctx, peer, key_domain, params, tool) do
        params =
          if tool == "workers.start",
            do:
              params |> team(ctx, key_domain) |> permission(ctx) |> conversation(ctx, key_domain),
            else: params

        if tool in ["workers.start", "workers.stop"],
          do: AgentRpc.ask(peer, key_domain, method, path, params, sender(ctx, key_domain)),
          else: AgentRpc.request(peer, key_domain, method, path, params, sender(ctx, key_domain))
      end

    case result do
      {:cross_domain, other} ->
        if again? and carried != nil and other in peer.allowed_domains,
          do: remote_send(ctx, peer, other, request, tool, false),
          else:
            {:error,
             "The #{params["ticket_ref"]} worker on #{peer.name} is in the #{other} domain."}

      result ->
        result
    end
  end

  # That machine cannot see how the caller runs. An older one reads past `run_free`, and gets no
  # start that needs `ask`.
  defp permission(params, ctx) do
    cond do
      Ontic.Helpers.permission(ctx.session) == :run_free -> Map.put(params, "run_free", true)
      AskFirst.keeps?(ctx.session) -> Map.put(params, "ask", true)
      true -> params
    end
  end

  # So a third machine can put the worker's row under the caller's.
  defp conversation(params, ctx, key_domain) do
    case Starters.conversation(ctx.session, key_domain) do
      nil -> params
      key -> Map.put(params, "conversation", key)
    end
  end

  # That machine does not know the caller's workers here (ontic.workers.team).
  defp team(params, ctx, domain) do
    case Workers.Team.names_for(ctx.session, domain) do
      [] -> params
      names -> Map.put(params, "team", names)
    end
  end

  defp crossing(ctx, peer, domain, params, "workers.start") do
    with :ok <- Crossing.check(ctx.session, domain, "A worker on #{peer.name} is #{domain} there"),
         do: {:ok, with_background(params, peer, domain)}
  end

  # A link with one domain takes a message of that domain alone (Ontic.Messages.OneDomain).
  defp crossing(ctx, %{allowed_domains: [only]} = peer, key, params, "workers.message") do
    message = %{
      sender_session_id: ctx.session.id,
      sender_domain: domain(ctx),
      target_instance: peer.name
    }

    with {:ok, _domain} <- OneDomain.leave(message, [only]) do
      {:ok,
       if(key == :personal,
         do: Map.put(params, "project_approval", Ecto.UUID.generate()),
         else: params
       )}
    end
  end

  # A peer takes a message to a personal worker once per id. An older one also
  # asks for the id.
  defp crossing(_ctx, _peer, :personal, params, "workers.message"),
    do: {:ok, Map.put(params, "project_approval", Ecto.UUID.generate())}

  defp crossing(_ctx, _peer, _domain, params, _tool), do: {:ok, params}

  # Only here, where the start has its id and the key that goes out is known.
  defp with_background(%{"prompt" => prompt} = params, peer, domain),
    do: %{params | "prompt" => LinkedBrief.add(prompt, params, peer, domain)}

  defp with_background(params, _peer, _domain), do: params

  defp domain(ctx), do: if(Context.work?(ctx), do: :work, else: :personal)

  # What goes under a work key names no personal agent.
  defp sender(ctx, key_domain) do
    if key_domain == :work and domain(ctx) == :personal,
      do: %{sender(ctx) | agent: "agent"},
      else: sender(ctx)
  end

  defp sender(ctx), do: %{agent: ctx.agent.slug || ctx.agent.id, session_id: ctx.session.id}

  defp notify(false), do: false
  defp notify("false"), do: false
  defp notify(_default_or_true), do: true

  # The calling session: its actor, agent and id, and its agent's project
  # for a ticket whose board no project holds.
  defp caller(%Context{} = ctx) do
    %{
      actor: ctx.actor,
      agent_id: ctx.agent.id,
      session_id: ctx.session.id,
      project: ctx.session.project_id && Repo.get(Project, ctx.session.project_id)
    }
  end
end
