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
  with this machine's agent key for the caller's domain, or, for a
  personal session only, the work key of a peer that serves only work. A
  work session never reaches a personal-only peer. A start or
  message whose key is in the other domain first passes the cross-domain
  notice (ontic.domains.req.cross_domain_notice): it goes when the owner
  allowed this session that domain, or this exact call once.
  A message to a personal worker or from a personal project always
  needs its own approval. Only the ticket reference goes to the peer
  when checking the destination domain.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Autonomy, Holds, Repo, Workers}
  alias Ontic.Fleet.{AgentRpc, RemoteNotify}
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Tools.Context

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "workers.start",
        "Start a worker session on one bw ticket, or on an ad-hoc brief for a repo with no board or a one-off job: its own git worktree, the Worker template's definition, run by Ontic. Pass ticket_ref or prompt, never both. The ticket must be on a configured board. If the ticket needs #{Ontic.Identity.display_name()} to decide, review or grant access, apply the #{Ontic.Identity.board_label()} label. A prompt needs a repo or a project (default: your project's repo), runs without the repo's stack unless stack is true, and its worker goes by a new adhoc- ref the answer names. Harness, model and profile default to the Worker template's and apply to this worker only. At most #{Workers.cap()} workers run at once; past that the worker queues and starts when a slot frees, and the answer says so. A ticket that already has a worker answers with that worker's state. A review-only ticket (a Contract-override line naming a review or report, or a Deliverable that says no code) gets its worktree without the repo's running stack, as make worktree-new STACK=0 makes it. A setup that fails removes the worktree it made, so starting again is safe. target devbox runs the code in a lane on the shared devbox instead of a local worktree, for work repos only, when this Mac has the devbox set up.",
        %{
          "board" =>
            str("The configured board path. Required when several boards share a ticket id."),
          "ticket_ref" => str("The bw ticket id, such as app-q02.21."),
          "prompt" => str("An ad-hoc brief, in place of a ticket. It is screened for secrets."),
          "repo" => str("For a prompt: a listed repo's key or checkout path."),
          "project" => str("For a prompt: a project's slug, whose repo the worker runs in."),
          "title" => str("For a prompt: what the worker's card and thread are called."),
          "name" =>
            str("For a prompt: a few words its adhoc- ref is made from. Default: the title."),
          "harness" => enum(~w(claude codex antigravity grok), "Default: the Worker template's."),
          "model" => str("Default: the Worker template's, or the harness's first model."),
          "profile" => str("Default: the Worker template's. The domain rule applies."),
          "target" =>
            enum(
              ~w(local devbox),
              "Where the code runs: local, a git worktree on this Mac, or devbox, a lane on the shared devbox. Default: local."
            ),
          "stack" =>
            bool(
              "false makes the worktree without the repo's running stack, for work that runs no app; true starts the stack even on a review-only ticket or a prompt. Default: false for a review-only ticket or a prompt, else true."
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
              "Current owner-accepted PM commitment revision when starting a protected project ticket."
            )
        }
      ),
      tool(
        "workers.status",
        "Each worker, or one: ticket, project, session_id, state (queued, starting, running, waiting on you, idle, failed to start, ended_early, crashed, or ended with end_reason), harness, model, profile, track stage (started, working, checks, pr_open, merged), last action, open holds with the minutes each has waited, PR number, setup_degraded, setup_log tail, stderr_tail, and own cleanup. A read: it starts and changes nothing.",
        %{
          "ticket_ref" => str("One worker's ticket or adhoc- ref. Default: newest workers."),
          "limit" => int("Number of workers to list. Default 50, at most 500."),
          "instance" =>
            str(
              "Another of #{Ontic.Identity.display_name()}'s machines to read, by its peers.json name."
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
              "Another of #{Ontic.Identity.display_name()}'s machines to read, by its peers.json name."
            )
        },
        ["ticket_ref"]
      ),
      tool(
        "workers.stop",
        "Stop a worker. A live one's session ends, and its worktree and branch stay as they are. A queued one leaves the queue. One whose session already ended, crashed or hit its quota is marked stopped and leaves the sidebar.",
        %{
          "ticket_ref" => str("The worker's bw ticket id or adhoc- ref."),
          "instance" => str("The machine the worker runs on, when not this one.")
        },
        ["ticket_ref"]
      ),
      tool(
        "workers.message",
        "Send a running worker a message. It is delivered at once between turns, or queued until the running turn ends.",
        %{
          "ticket_ref" => str("The worker's bw ticket id or adhoc- ref."),
          "text" => str("What to tell the worker."),
          "instance" => str("The machine the worker runs on, when not this one.")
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

  defp route(tool, args, ctx) do
    case optional(args, "instance") do
      nil ->
        local(tool, args, ctx)

      instance ->
        if instance == Ontic.Instances.name(),
          do: local(tool, args, ctx),
          else: remote(tool, args, ctx, instance)
    end
  end

  defp local("workers.start", args, ctx) do
    run = [
      pm_revision: optional(args, "pm_revision"),
      board: optional(args, "board"),
      harness: optional(args, "harness"),
      model: optional(args, "model"),
      profile: optional(args, "profile"),
      stack: stack(args["stack"]),
      target: optional(args, "target"),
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

  # A work session never borrows a personal key (ontic.domains.req.scoped_reads).
  # A personal session may use a work-only peer's key after the notice.
  defp remote(tool, args, ctx, instance) do
    with {:ok, method, path, params, carried} <- remote_request(tool, args),
         {:ok, peer} <- AgentRpc.peer(instance),
         {:ok, from} <- key_domain(domain(ctx), peer) do
      request = {method, path, params, carried}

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
        case remote_send(ctx, peer, from, request, tool) do
          {:ok, %{} = body} when tool == "workers.start" ->
            if notify(args["notify"]) and not Map.has_key?(body, :hold) do
              ref = body["ticket"] || optional(args, "ticket_ref")

              if is_binary(ref) and ref != "" do
                _ = RemoteNotify.register(peer.name, ref, ctx.session, body["status"])
              end

              {:ok, Map.put(body, "notify", true)}
            else
              {:ok, body}
            end

          other ->
            other
        end
      end
    end
  end

  defp key_domain(domain, peer) do
    cond do
      domain in peer.allowed_domains ->
        {:ok, domain}

      domain == :work ->
        {:error, "#{peer.name} runs only personal workers, which a work session cannot reach."}

      true ->
        {:ok, hd(peer.allowed_domains)}
    end
  end

  defp remote_request("workers.start", args) do
    params =
      for key <- ~w(ticket_ref board prompt repo project title name harness model profile target),
          value = optional(args, key),
          into: %{},
          do: {key, value}

    params =
      if is_boolean(stack(args["stack"])),
        do: Map.put(params, "stack", stack(args["stack"])),
        else: params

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

  # A text that crosses domains passes the notice before it leaves. A
  # worker the peer says is in the other domain passes it too, then the
  # call goes once more with that domain's key.
  defp remote_send(ctx, peer, key_domain, request, tool, again? \\ true) do
    {method, path, params, carried} = request

    result =
      with {:ok, params} <- notice(ctx, peer, key_domain, params, carried, tool, not again?) do
        AgentRpc.request(peer, key_domain, method, path, params, sender(ctx))
      end

    case result do
      {:cross_domain, other} ->
        if again? and carried != nil and not Context.work?(ctx) and other in peer.allowed_domains,
          do: remote_send(ctx, peer, other, request, tool, false),
          else:
            {:error,
             "The #{params["ticket_ref"]} worker on #{peer.name} is in the #{other} domain."}

      {:held, answer} ->
        {:ok, answer}

      result ->
        result
    end
  end

  defp notice(_ctx, _peer, _domain, params, nil, _tool, _peer_requested?), do: {:ok, params}

  defp notice(ctx, peer, domain, params, text, tool, peer_requested?) do
    session = ctx.session
    caller_domain = domain(ctx)
    to = "#{peer.name}:#{params["ticket_ref"] || "workers.start"}"
    source = Ontic.Messages.personal_project(session)

    needs_project_approval? =
      peer_requested? and tool == "workers.message" and domain == :personal

    if not needs_project_approval? and
         (domain == caller_domain or Rows.cross_domain_allowed?(session.id, domain) or
            cross_domain_autonomous?(session)) do
      {:ok, params}
    else
      digest = Holds.crossing_digest(to, domain, source, params)

      case Holds.use_crossing(session.id, tool, digest, text) do
        {:ok, hold} when tool == "workers.message" and domain == :personal ->
          {:ok, Map.put(params, "project_approval", hold.id)}

        {:ok, _} ->
          {:ok, params}

        :none ->
          # Also check a relaxed target-scoped approval so minor rewording on
          # retry after approval does not lock the caller out.
          case Holds.use_crossing_target(session.id, tool, to, domain) do
            {:ok, hold} when tool == "workers.message" and domain == :personal ->
              {:ok, Map.put(params, "project_approval", hold.id)}

            {:ok, _} ->
              {:ok, params}

            :none ->
              hold(ctx, peer, domain, to, text, tool, false, digest)
          end
      end
    end
  end

  defp cross_domain_autonomous?(session) do
    autonomy = Rows.autonomy(session.id) || Autonomy.for_session(session)
    autonomy["cross_domain"] == true
  end

  defp hold(ctx, peer, domain, to, text, tool, boundary?, digest) do
    target =
      case String.split(to, ":", parts: 2) do
        [_peer, "workers.start"] -> "a #{domain} worker on #{peer.name}"
        [_peer, ref] -> "the #{ref} worker on #{peer.name}"
      end

    info = %{
      to: to,
      sender: sender_name(ctx),
      sender_domain: domain(ctx),
      target: target,
      target_domain: domain,
      crosses_project: boundary?,
      digest: digest,
      target_session_id: nil,
      target_agent_id: nil
    }

    case Holds.open_cross_domain(ctx.session, info, text, tool) do
      {:ok, hold} ->
        {:held,
         %{
           delivery: "waiting for #{Ontic.Identity.display_name()}",
           hold: hold.ref,
           message:
             "#{tool} to #{target} crosses into the #{domain} domain, so it waits for #{Ontic.Identity.display_name()}'s sign-off. " <>
               "Ontic tells you when they answer. If they allow it, call #{tool} again with the same arguments."
         }}

      {:error, _reason} ->
        {:error,
         "Ontic could not hold that cross-domain call for #{Ontic.Identity.display_name()}. Try again."}
    end
  end

  defp domain(ctx), do: if(Context.work?(ctx), do: :work, else: :personal)

  defp sender(ctx), do: %{agent: ctx.agent.slug || ctx.agent.id, session_id: ctx.session.id}

  defp sender_name(%Context{session: %{kind: :worker, ticket_ref: ref}}) when is_binary(ref),
    do: "the #{ref} worker"

  defp sender_name(ctx), do: ctx.agent.name

  defp stack(value) when is_boolean(value), do: value
  defp stack("false"), do: false
  defp stack("true"), do: true
  defp stack(_value), do: nil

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
