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

  alias Ontic.{Repo, Workers}
  alias Ontic.Context.LinkedBrief
  alias Ontic.Domains.Crossing
  alias Ontic.Fleet.{AgentRpc, RemoteNotify}
  alias Ontic.Projects.Project
  alias Ontic.Tools.Context

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "workers.start",
        "Start a worker session on one bw ticket, or on an ad-hoc brief for a repo with no board or a one-off job: its own git worktree, the Worker template's definition, run by Ontic. Pass ticket_ref or prompt, never both. The ticket must be on a configured board. If the ticket needs #{Ontic.Identity.display_name()} to decide, review or grant access, apply the #{Ontic.Identity.board_label()} label. A prompt needs a repo or a project (default: your project's repo), and its worker goes by a new adhoc- ref the answer names. Harness, model and profile default to the Worker template's and apply to this worker only. At most #{Workers.cap()} workers run at once; past that the worker queues and starts when a slot frees, and the answer says so. A ticket that already has a worker answers with that worker's state. A problem while its worktree was set up never stops it: the answer and the worker's first message name the problem.",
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
              "Current owner-accepted PM commitment revision when starting a protected project ticket."
            )
        }
        |> Map.merge(Crossing.argument())
      ),
      tool(
        "workers.status",
        "Each worker, or one: ticket, project, session_id, state (queued, starting, running, waiting on you, idle, failed to start, ended_early, crashed, or ended with end_reason), harness, model, profile, track stage (started, working, checks, pr_open, merged), last action, open holds with the minutes each has waited, PR number, setup_log tail, stderr_tail, and own cleanup. With ticket_ref also its branch and commit, whether origin has that commit (pushed) and the files that are not committed. A read: it starts and changes nothing.",
        %{
          "ticket_ref" => str("One worker's ticket or adhoc- ref. Default: newest workers."),
          "limit" => int("Number of workers to list. Default 50, at most 500."),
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
    instance = optional(args, "instance")
    here = Ontic.Instances.name()

    if instance in [nil, here],
      do: "workers.start" |> local(args, ctx) |> also_on(args, nil, ctx),
      else: "workers.start" |> remote(args, ctx, instance) |> also_on(args, instance, ctx)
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

  # `machine/ref` is a worker's full name, as the answer to its start gives it.
  defp named(args) do
    with nil <- optional(args, "instance"),
         [machine, ref] when machine != "" and ref != "" <-
           String.split(optional(args, "ticket_ref") || "", "/", parts: 2) do
      Map.merge(args, %{"instance" => machine, "ticket_ref" => ref})
    else
      _plain -> args
    end
  end

  # No machine named: a worker that runs here, else the last start of the two, here or
  # by this chat on a linked machine.
  defp elsewhere(tool, args, ctx) do
    ref = optional(args, "ticket_ref")
    peer = ref && linked(ref, ctx.session)

    case peer && remote(tool, args, ctx, peer) do
      nil -> local(tool, args, ctx)
      {:ok, %{} = body} -> {:ok, Map.put_new(body, "instance", peer)}
      answer -> answer
    end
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
    workers =
      Workers.status(optional(args, "ticket_ref"), ctx.now,
        limit: integer(args, "limit"),
        work_only: Context.work?(ctx),
        shared_project_id: ctx.shared_project_id
      )

    {:ok, %{workers: workers}}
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
    with {:ok, ref} <- required(args, "ticket_ref"), do: Workers.stop(caller(ctx), ref)
  end

  defp local("workers.message", args, ctx) do
    with {:ok, ref} <- required(args, "ticket_ref"),
         {:ok, text} <- required(args, "text") do
      Workers.message(caller(ctx), ref, text)
    end
  end

  ## Another machine

  # The key of the other domain reads for a personal session, and starts for a
  # thread whose owner agreed to cross (Ontic.Domains.Crossing).
  defp remote(tool, args, ctx, instance) do
    with {:ok, method, path, params, carried} <- remote_request(tool, args),
         {:ok, peer} <- AgentRpc.peer(instance),
         :ok <- begins_there(params["from"], peer.name),
         {:ok, from} <- key_domain(ctx, peer) do
      params =
        if tool == "workers.start", do: Context.with_account(params, ctx, peer), else: params

      request = {method, path, params, carried}

      if tool == "workers.start",
        do: remote_start(ctx, peer, from, request, notify(args["notify"])),
        else: tool |> remote_call(ctx, peer, from, request) |> followed(tool, peer, params, ctx)
    end
  end

  # An older Ontic would drop the branch and start the work on the default one.
  defp begins_there(nil, _name), do: :ok

  defp begins_there(branch, name) do
    with :ok <- Workers.valid_from(branch) do
      case Workers.starts_from?(name) do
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

  defp remote_call(tool, ctx, peer, from, {method, path, params, _carried} = request) do
    if tool == "workers.message" and from == :personal do
      # Ask which key the worker requires before sending the message body.
      case AgentRpc.request(
             peer,
             from,
             method,
             path,
             Map.take(params, ["ticket_ref"]),
             sender(ctx)
           ) do
        {:cross_domain, target} when target in [:work, :personal] ->
          if target in peer.allowed_domains,
            do: remote_send(ctx, peer, target, request, tool, false),
            else: {:error, "The worker is in the #{target} domain."}

        {:error, _} = error ->
          error

        _ ->
          {:error, "The peer did not confirm the worker's domain."}
      end
    else
      remote_send(ctx, peer, from, request, tool)
    end
  end

  # What a call means for the watch of the worker it was about.
  defp followed({:ok, _body} = answer, "workers.message", peer, params, ctx) do
    RemoteNotify.expect_round(peer.name, params["ticket_ref"], ctx.session)
    answer
  end

  defp followed({:ok, _body} = answer, "workers.stop", peer, params, ctx) do
    RemoteNotify.stopped(peer.name, params["ticket_ref"], ctx.session)
    answer
  end

  defp followed(answer, "workers.stop", peer, %{"ticket_ref" => ref}, ctx) do
    if RemoteNotify.no_answer?(answer) and RemoteNotify.keep_stop(peer.name, ref, ctx.session) do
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

  # A start gets an id before it leaves, so the machine that gets it twice runs it
  # once and can say later what became of it (ontic.workers.start_once). An older
  # machine is sent none. One not heard from yet gets it and is promised nothing.
  defp remote_start(ctx, peer, from, {method, path, params, carried}, notify?) do
    once? = Workers.starts_once?(peer.name)

    opened =
      RemoteNotify.open(peer.name, params, ctx.session, new: once? != false, notify: notify?)

    params =
      case opened do
        {_new_or_again, watch} -> Map.put(params, "start_id", watch.start_id)
        nil -> params
      end

    case {remote_send(ctx, peer, from, {method, path, params, carried}, "workers.start"), opened} do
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
      {{:error, _why} = refused, {:new, watch}} ->
        RemoteNotify.refused(watch)
        refused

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
      for key <- ~w(ticket_ref board prompt repo project title name harness model profile from),
          value = optional(args, key),
          into: %{},
          do: {key, value}

    cond do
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
        params = if tool == "workers.start", do: team(params, ctx, key_domain), else: params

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
