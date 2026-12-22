defmodule Ontic.ExternalSessions.Attach do
  @moduledoc """
  Zero-copy, idempotent attachment of an external CLI transcript (Claude,
  Codex, Antigravity, or Grok) as a first-class native Ontic `Thread` +
  `Session` pointing straight at the disk transcript without copying bytes.

  When `mode: :native` (the default), the created thread preserves the
  imported session's `{harness, profile}` override so sending a message in the
  thread natively resumes the CLI session (receiving a one-time `:takeover`
  `<ontic-context>` block on first resume), even when attached inside a
  project whose PM runs a different harness.

  When `mode: :handoff`, the thread runs on the target project PM's (or
  specified) harness/profile while the attached external session ends with
  `:handed_off`, so the first message starts a fresh session carrying the
  external conversation via `Ontic.Context.Handoff`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Domains, ExternalSessions, Harness, Instances, Projects, Repo, Threads}
  alias Ontic.Agents.Presence
  alias Ontic.Harness.Models
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @work_host_refusal "This host runs work only, so it attaches nothing on a personal project or profile."
  @title_max 100

  @doc """
  Attaches `source` (either an entry map from `Ontic.ExternalSessions` or a
  file path / session ID string) as a first-class Ontic thread.

  Idempotent: if a non-archived thread already holds a session for the same
  `{harness, harness_session_id}` or `external_path`, returns
  `{:ok, existing_thread}` without creating a duplicate.

  Options:
    * `:project_id` — optional `Project.t()` or UUID string (`nil` for standalone)
    * `:mode` — `:native` (default) or `:handoff`
    * `:title` — optional thread title (defaults to first prompt snippet)
    * `:profile` — optional profile override for the attached session
    * `:model` — optional model override
    * `:permission` — optional `:run_free | :ask` override
    * `:agent` — optional chat agent (struct, slug, or id) for standalone threads
    * `:by` — actor creating the thread (default `:owner`)
  """
  @spec attach(ExternalSessions.entry() | String.t(), keyword()) ::
          {:ok, Thread.t()} | {:error, term()}
  def attach(source, opts \\ []) do
    with {:ok, %{thread: thread}} <- attach_detailed(source, opts) do
      {:ok, thread}
    end
  end

  @doc """
  Like `attach/2`, returning `{:ok, %{thread:, session:, created?: boolean()}}`.
  """
  @spec attach_detailed(ExternalSessions.entry() | String.t(), keyword()) ::
          {:ok, %{thread: Thread.t(), session: Session.t(), created?: boolean()}}
          | {:error, term()}
  def attach_detailed(source, opts \\ []) do
    with {:ok, entry} <- resolve_entry(source, opts),
         :ok <- validate_entry(entry),
         {:ok, project} <- resolve_project(opts[:project_id]) do
      mode = Keyword.get(opts, :mode, :native)

      if mode not in [:native, :handoff] do
        {:error, {:invalid_mode, mode}}
      else
        do_attach(entry, project, mode, opts)
      end
    end
  end

  defp resolve_entry(%{} = entry, _opts), do: {:ok, entry}

  defp resolve_entry(path_or_id, opts) when is_binary(path_or_id) do
    ExternalSessions.inspect_source(path_or_id, opts)
  end

  defp resolve_entry(_other, _opts), do: {:error, :invalid_source}

  defp validate_entry(%{harness: harness, session_id: id, path: path})
       when harness in [:claude, :codex, :antigravity, :grok] and is_binary(id) and id != "" and
              is_binary(path) do
    if ExternalSessions.valid_external_path?(path) do
      :ok
    else
      {:error, :invalid_path}
    end
  end

  defp validate_entry(_), do: {:error, :invalid_source}

  defp resolve_project(nil), do: {:ok, nil}
  defp resolve_project(%Project{} = project), do: {:ok, project}

  defp resolve_project(id) when is_binary(id) do
    case Projects.get(id, as: :owner) do
      %Project{} = project -> {:ok, project}
      nil -> {:error, :no_project}
    end
  end

  defp resolve_project(_), do: {:error, :no_project}

  defp do_attach(entry, project, mode, opts) do
    lock_key = "external_session_attach:#{entry.harness}:#{entry.session_id}"

    result =
      Repo.transact(fn ->
        Repo.advisory_lock!(lock_key)

        case find_existing(entry) do
          {%Thread{} = thread, %Session{} = session} ->
            {:ok, %{thread: thread, session: session, created?: false}}

          nil ->
            create_thread_and_session(entry, project, mode, opts)
        end
      end)

    case result do
      {:ok, %{created?: true, session: session} = payload} ->
        Presence.announce(session)
        {:ok, payload}

      other ->
        other
    end
  end

  defp find_existing(entry) do
    row =
      Repo.one(
        from s in Session,
          join: t in Thread,
          on: t.id == s.thread_id,
          where: is_nil(t.archived_at),
          where:
            (s.harness == ^entry.harness and s.harness_session_id == ^entry.session_id) or
              s.external_path == ^entry.path,
          order_by: [desc: s.inserted_at],
          limit: 1,
          select: {t, s}
      )

    case row do
      {%Thread{} = t, %Session{} = s} -> {t, s}
      _ -> nil
    end
  end

  defp create_thread_and_session(entry, project, mode, opts) do
    harness = entry.harness
    session_profile = opts[:profile] || entry.profile || default_profile(harness, project)
    session_domain = resolve_domain(harness, session_profile, entry[:domain], project)
    target = domain_target(project, opts[:agent])

    cond do
      work_host_refuses?(project, {harness, session_profile}, session_domain) ->
        {:error, {:refused, @work_host_refusal}}

      mode == :native and not Domains.allowed?(target, {harness, session_profile}) ->
        {:error, {:refused, Domains.refusal(target, {harness, session_profile})}}

      true ->
        model = resolve_model(harness, session_profile, opts[:model])
        title = resolve_title(entry, opts[:title])
        by = Keyword.get(opts, :by, :owner)

        thread_attrs =
          %{title: title}
          |> maybe_put(:permission, opts[:permission])
          |> then(fn attrs ->
            if mode == :native do
              Map.merge(attrs, %{
                harness: harness,
                profile: session_profile,
                model: model
              })
            else
              attrs
            end
          end)

        with {:ok, thread} <- create_thread(project, thread_attrs, opts, by),
             %{} = agent <- Agents.get(thread.agent_id) || {:error, :no_agent},
             %{} = version <- Agents.current_version(agent) || {:error, :no_agent_version} do
          now = DateTime.utc_now()
          started_at = usec(entry[:started_at] || entry[:modified_at] || now)
          ended_at = usec(entry[:modified_at] || now)
          end_reason = if mode == :handoff, do: :handed_off, else: :idle

          pointer = build_pointer(entry)

          session =
            %Session{
              id: Ecto.UUID.generate(version: 7),
              agent_id: agent.id,
              agent_version_id: version.id,
              kind: :chat,
              harness: harness,
              model: model,
              profile: session_profile,
              domain: session_domain,
              project_id: thread.project_id,
              thread_id: thread.id,
              cwd: if(is_binary(entry[:cwd]) and entry[:cwd] != "", do: entry[:cwd]),
              harness_session_id: entry.session_id,
              pointer: pointer,
              source: "external",
              context_primed_at: nil,
              external_path: entry.path,
              status: :ended,
              end_reason: end_reason,
              started_at: started_at,
              ended_at: ended_at,
              last_seq: 0
            }
            |> Repo.insert!()

          {:ok, %{thread: thread, session: session, created?: true}}
        end
    end
  end

  defp create_thread(%Project{} = project, attrs, _opts, by) do
    Threads.create(project, attrs, by: by)
  end

  defp create_thread(nil, attrs, opts, by) do
    attrs = if opts[:agent], do: Map.put(attrs, :agent, opts[:agent]), else: attrs
    Threads.create_standalone(attrs, by: by)
  end

  defp build_pointer(entry) do
    %{
      "harness" => Atom.to_string(entry.harness),
      "id" => entry.session_id,
      "home" => entry[:profile_home],
      "store" => if(entry[:profile_home], do: entry.path),
      "external_path" => entry.path,
      "fallback_path" => entry[:fallback_path]
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp resolve_model(harness, profile, requested) do
    candidates = Models.models(harness, profile) ++ Models.models(harness)

    cond do
      is_binary(requested) and requested != "" and
          (candidates == [] or requested in candidates) ->
        requested

      match?([_ | _], Models.models(harness, profile)) ->
        hd(Models.models(harness, profile))

      true ->
        Models.default_model(harness)
    end
  end

  defp resolve_title(_entry, title) when is_binary(title) do
    case String.trim(title) do
      "" -> nil
      t -> String.slice(t, 0, @title_max)
    end
  end

  defp resolve_title(entry, _nil) do
    case entry[:first_prompt] do
      text when is_binary(text) and text != "" ->
        text
        |> String.replace(~r/\s+/u, " ")
        |> String.trim()
        |> truncate_title()

      _ ->
        folder = if is_binary(entry[:cwd]), do: " (#{Path.basename(entry.cwd)})", else: ""
        "#{Harness.label(entry.harness)} session#{folder}"
    end
  end

  defp truncate_title(text) do
    if String.length(text) <= @title_max do
      text
    else
      String.slice(text, 0, @title_max - 1) |> String.trim_trailing() |> Kernel.<>("…")
    end
  end

  defp default_profile(harness, %Project{domain: domain}) do
    snapshot = Domains.snapshot(nil)

    Enum.find(Ontic.Runtime.Profiles.list(harness), fn name ->
      Domains.mapped_domain(snapshot, {harness, name}) == domain
    end) || List.first(Ontic.Runtime.Profiles.list(harness)) || "default"
  end

  defp default_profile(harness, nil) do
    List.first(Ontic.Runtime.Profiles.list(harness)) || "default"
  end

  defp resolve_domain(harness, profile, entry_domain, project) do
    Domains.domain_of({harness, profile}) ||
      entry_domain ||
      (project && project.domain) ||
      if(Instances.local_domains() == [:work], do: :work, else: :personal)
  end

  defp domain_target(%Project{} = project, _agent), do: project

  defp domain_target(nil, agent_opt) do
    agent =
      case agent_opt do
        %Agents.Agent{} = a -> a
        ref when is_binary(ref) -> Agents.get(ref)
        _ -> Threads.default_agent()
      end

    if agent && agent.slug == Threads.plain_slug(), do: :plain, else: nil
  end

  defp work_host_refuses?(project, profile, session_domain) do
    Instances.local_domains() == [:work] and
      (session_domain == :personal or
         (project != nil and project.domain == :personal) or
         Domains.domain_of(profile) == :personal)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp usec(%DateTime{microsecond: {us, _}} = dt), do: %{dt | microsecond: {us, 6}}
  defp usec(_), do: DateTime.utc_now()
end
