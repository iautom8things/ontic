defmodule Ontic.ThreadGroups.Open do
  @moduledoc """
  Opens a project thread for an agent (ontic.tools.thread_open): what
  `thread.open` does on this machine, and what `POST
  /peer/v1/agent/threads` does for an agent on another of the owner's
  machines.

  It checks before it writes anything: a title and a brief, a project
  with a PM, a project in the caller's domain (`{:cross_domain, domain}`
  otherwise, so the caller's side decides), and room under the caller's
  workspace limit for live threads it opened or an owner approval.
  Then it opens the thread on the
  project's PM with the harness, model and profile asked for
  (`Ontic.Threads.create/3`, which checks the picks and the host's domain
  rule), in Run free when the caller is a chat here that runs free, starts
  its session through `Ontic.Runtime.start_session/2`, the one launch path,
  and sends it the brief as a message from the caller, sent with
  `thread.open`, so its first turn starts at once and its inbox row names
  who asked.

  The cap counts the sessions whose inbox holds a `thread.open` brief
  from the caller (`sender_session_id`, and `sender_instance` for a
  caller on another machine) and that have not ended.
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ontic.{Projects, Repo, Runtime, Threads}
  alias Ontic.Projects.{Project, Shared}
  alias Ontic.Runtime.Inbox.Row
  alias Ontic.Safety.AskFirst
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Starter

  @via "thread.open"

  @typedoc """
  The caller: its session id, its name, its machine when it is not this
  one, and the domain it may open threads in. `ask?` says that its machine sent the word "ask". `link` is the domain of its machine's link when the
  owner opened all of the project to that link (`Ontic.Threads.create/3`).
  """
  @type from :: %{
          required(:session_id) => String.t(),
          required(:domain) => :work | :personal,
          optional(:name) => String.t(),
          optional(:session) => Session.t(),
          optional(:instance) => String.t() | nil,
          optional(:opener) => String.t() | nil,
          optional(:link) => :work | :personal,
          optional(:ask?) => boolean()
        }

  @doc "The `via` a thread.open brief carries."
  @spec via() :: String.t()
  def via, do: @via

  @doc "How many threads one caller may have open at once."
  @spec cap() :: pos_integer()
  def cap, do: Ontic.Settings.limit(:thread_open_cap)

  @doc """
  Opens a thread from `args` (string keys: `title`, `brief`, `project`,
  and optionally `harness`, `model`, `profile` and `account`) for `from`. Answers the
  thread's id, its session, its stable key (`thread:<id>`), title,
  project, harness, model and login, or `{:cross_domain, domain}` when the
  project sits in the other domain, or `{:error, message}`.
  """
  @spec open(from(), map()) ::
          {:ok, map()} | {:cross_domain, :work | :personal} | {:error, String.t()}
  def open(from, args), do: open(from, args, &same_domain(&1, from.domain))

  @doc false
  def open(from, args, authorize) do
    :global.trans(
      {{__MODULE__, from[:instance], from.session_id}, self()},
      fn ->
        open_locked(from, args, authorize)
      end,
      [node()],
      :infinity
    )
  end

  defp open_locked(from, args, authorize) do
    with {:ok, title} <- title(args["title"]),
         {:ok, brief} <- brief(args["brief"]),
         {:ok, project} <- project(args["project"]),
         permission when permission == :ok or is_function(permission, 0) <- authorize.(project),
         :ok <- room(from, args),
         {:ok, thread} <- create(project, title, args, from) do
      case launch_and_brief(thread, brief, from) do
        {:ok, session_id} ->
          case consume(permission) do
            :ok ->
              {:ok,
               %{
                 thread_id: thread.id,
                 session_id: session_id,
                 key: "thread:" <> thread.id,
                 title: thread.title,
                 project: project.slug,
                 harness: to_string(thread.harness),
                 model: thread.model,
                 login: Ontic.Logins.label({thread.harness, thread.profile})
               }}

            error ->
              cleanup_failed_open(thread, session_id)
              error
          end

        {:error, _} = error ->
          cleanup_failed_open(thread, nil)
          error
      end
    end
  end

  defp launch_and_brief(thread, brief, from) do
    with {:ok, session_id} <- start(thread) do
      case send_brief(session_id, thread.id, brief, from) do
        :ok ->
          {:ok, session_id}

        {:error, _} = error ->
          _ = Runtime.end_session(session_id)
          error
      end
    end
  end

  defp cleanup_failed_open(thread, session_id) do
    if is_binary(session_id), do: _ = Runtime.end_session(session_id)

    has_session? = Repo.exists?(from s in Session, where: s.thread_id == ^thread.id)

    if has_session? do
      _ = Threads.archive(thread)
    else
      _ = Repo.delete(thread)
    end

    :ok
  end

  @doc "The domain of the project named `slug` here, or nil."
  @spec project_domain(String.t() | nil) :: :work | :personal | nil
  def project_domain(slug) do
    case project(slug) do
      {:ok, project} -> project.domain
      _missing -> nil
    end
  end

  @doc "What an agent hears that names a project nobody has here."
  @spec unknown(String.t()) :: String.t()
  # copy: agent
  def unknown(slug), do: "No project here is named #{slug}. projects.list shows them."

  defp title(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, "title is required."}
      title -> {:ok, title}
    end
  end

  defp title(_text), do: {:error, "title is required."}

  defp brief(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, "brief is required."}
      text -> {:ok, text}
    end
  end

  defp brief(_text), do: {:error, "brief is required."}

  defp project(slug) when is_binary(slug) and slug != "" do
    case Projects.get_by_slug(String.trim(slug), as: :owner) do
      %Project{} = project -> {:ok, project}
      nil -> {:error, unknown(slug)}
    end
  end

  defp project(_slug),
    do:
      {:error,
       "project is required: a thread runs on a project's PM. For a one-off check with no project, use helpers.ask."}

  defp same_domain(%Project{domain: domain}, caller) when domain in [:work, :personal] do
    if domain == caller, do: :ok, else: {:cross_domain, domain}
  end

  defp same_domain(_project, _caller), do: :ok

  # Keep a one-time project approval available while a limit decision is pending.
  defp consume(:ok), do: :ok
  defp consume(spend), do: spend.()

  defp room(%{session: session} = from, args) do
    Ontic.Holds.check_limit(
      session,
      @via,
      args,
      "thread_open_cap",
      "threads",
      open_count(from),
      cap()
    )
  end

  # Peer sessions log an advisory warning past the soft cap instead of blocking.
  defp room(from, _args) do
    running = open_count(from)
    limit = cap()

    if running >= limit do
      Logger.warning(
        "Ontic.ThreadGroups.Open: soft thread_open_cap exceeded for peer " <>
          "(instance=#{from[:instance]}, session=#{from[:session_id]}, running=#{running}, cap=#{limit})"
      )
    end

    :ok
  end

  @doc "How many threads `from` opened that have not ended."
  @spec open_count(from()) :: non_neg_integer()
  def open_count(from) do
    instance = from[:instance]

    query =
      from r in Row,
        join: s in Session,
        on: s.id == r.session_id,
        where: r.via == @via and r.sender_session_id == ^from.session_id and s.status != :ended,
        select: count(r.session_id, :distinct)

    query =
      if instance,
        do: from([r, _s] in query, where: r.sender_instance == ^instance),
        else: from([r, _s] in query, where: is_nil(r.sender_instance))

    Repo.one(query)
  end

  defp create(project, title, args, from) do
    attrs = %{
      title: title,
      harness: args["harness"],
      model: args["model"],
      profile: args["profile"],
      permission: permission(from)
    }

    case Threads.create(project, attrs,
           by: :agent,
           session: from[:session],
           account: args["account"],
           link: from[:link],
           bind: starter(from)
         ) do
      {:ok, thread} ->
        with {:ok, thread} <- link_login(thread, from[:instance]), do: seen(thread, project, from)

      {:error, :no_pm} ->
        {:error, "#{project.slug} has no PM to run a thread."}

      {:error, {:refused, why}} ->
        {:error, why}

      {:error, %Ecto.Changeset{}} ->
        {:error, "Ontic could not open that thread. Check the picks."}

      {:error, why} when is_binary(why) ->
        {:error, why}

      {:error, _why} ->
        {:error, "Ontic could not open that thread. Try again."}
    end
  end

  # The login can be the pick of the call or of the project's PM.
  defp link_login(thread, nil), do: {:ok, thread}

  defp link_login(thread, instance) do
    domain = Ontic.Fleet.Served.only_domain(instance)

    case Ontic.Domains.link_refusal(domain, {thread.harness, thread.profile}) do
      nil ->
        {:ok, thread}

      why ->
        cleanup_failed_open(thread, nil)
        {:error, why}
    end
  end

  # Its PM can lead a closed project too, and then the link would not see the thread.
  defp seen(thread, project, %{link: link}) when link != nil do
    if link |> Shared.with_link() |> Shared.open?(:thread, thread.id) do
      {:ok, thread}
    else
      cleanup_failed_open(thread, nil)
      {:error, unknown(project.slug)}
    end
  end

  defp seen(thread, _project, _from), do: {:ok, thread}

  defp starter(%{instance: instance} = from) when is_binary(instance),
    do: Starter.agent(from[:name], from[:opener], instance)

  defp starter(from), do: Starter.session(from.session_id)

  # One that asks opens one that asks, when the owner said so here or the other machine sent the
  # word (ontic.workers.keeps_ask).
  defp permission(from) do
    if AskFirst.caller?(from), do: :ask, else: passed_on(from)
  end

  # Run free passes from a thread here to the ones it opens, and is saved as
  # the new thread's own pick. Nil leaves the PM's default: for an Ask me
  # thread, a worker, and a caller on another machine, whose mode is unknown.
  defp passed_on(%{session: %Session{kind: :chat} = session}) do
    if Ontic.Helpers.permission(session) == :run_free, do: :run_free
  end

  defp passed_on(_from), do: nil

  defp start(thread) do
    case Runtime.start_session(thread.agent_id, kind: :chat, thread_id: thread.id) do
      {:ok, id} -> {:ok, id}
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, _why} -> {:error, "The thread opened, but its session did not start. Try again."}
    end
  end

  defp send_brief(session_id, thread_id, brief, from) do
    sender =
      %{session_id: from.session_id, via: @via}
      |> Map.merge(
        if from[:instance], do: %{instance: from.instance, name: from[:name]}, else: %{}
      )

    case Runtime.send_peer(session_id, brief, sender, message_id: "open-" <> thread_id) do
      {:error, :not_live} -> {:error, "The thread's session ended before it took the brief."}
      {:error, _reason} -> {:error, "The thread's session did not accept the brief."}
      _sent -> :ok
    end
  end
end
