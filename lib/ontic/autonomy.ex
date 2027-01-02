defmodule Ontic.Autonomy do
  @moduledoc """
  Per-project default and per-agent override autonomy grants.

  Stored as a JSONB map on `projects.autonomy` (project defaults) and
  `agent_versions.autonomy` (per-agent overrides; an absent or `nil` key
  inherits the project default, while an explicit value overrides it).
  Only the owner may edit these fields — agents may read their effective
  grants via prompt summary lines, never mutate them.

  Hard floors that NEVER auto-approve regardless of autonomy settings:
    * `slack_usergroups_*`
    * every server except Slack and Jira, such as database and remote shell
      tools, `relay` and `mcpd-questions`
  """

  alias Ontic.Agents
  alias Ontic.Agents.Version
  alias Ontic.Holds.Hold
  alias Ontic.Projects
  alias Ontic.Projects.Project
  alias Ontic.Repo

  @defaults %{
    "slack_reply" => false,
    "slack_post" => false,
    "slack_react_mark" => false,
    "slack_channels" => [],
    "jira_comment" => false,
    "jira_transition" => false,
    "jira_edit" => false,
    "jira_projects" => [],
    "cross_domain" => false,
    "linked_messages" => false,
    "routines_auto" => false,
    "outside_agents" => false
  }

  @boolean_keys ~w(
    slack_reply
    slack_post
    slack_react_mark
    jira_comment
    jira_transition
    jira_edit
    cross_domain
    linked_messages
    routines_auto
    outside_agents
  )

  @list_keys ~w(slack_channels jira_projects)
  @keys @boolean_keys ++ @list_keys

  @atom_to_string Map.new(@keys, fn key -> {String.to_atom(key), key} end)

  @scope_map [
    {"slack_reply", "slack:reply"},
    {"slack_post", "slack:post"},
    {"slack_react_mark", "slack:react"},
    {"jira_comment", "jira:comment"},
    {"jira_transition", "jira:transition"},
    {"jira_edit", "jira:edit"}
  ]

  @max_targets 256
  @max_target_bytes 64
  @control_chars ~r/[\p{Cc}\p{Zl}\p{Zp}]/u

  @type t :: %{String.t() => boolean() | [String.t()]}
  @type mcpd_grants :: %{String.t() => [String.t()]}

  @doc "Default effective autonomy map (all opt-in capabilities off)."
  @spec defaults() :: t()
  def defaults, do: @defaults

  @doc "All valid autonomy string keys."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "Boolean autonomy toggle keys."
  @spec boolean_keys() :: [String.t()]
  def boolean_keys, do: @boolean_keys

  @doc "Allowlist autonomy keys."
  @spec list_keys() :: [String.t()]
  def list_keys, do: @list_keys

  @doc """
  Validates and normalizes a raw autonomy map (project defaults or per-agent
  overrides).

  Rejects unknown keys and invalid value types. `nil` values are dropped so
  explicitly clearing an agent override reverts it to inherit from its project.
  """
  @spec validate(term()) :: {:ok, map()} | {:error, String.t()}
  def validate(nil), do: {:ok, %{}}

  def validate(map) when is_map(map) and not is_struct(map) do
    Enum.reduce_while(map, {:ok, %{}}, fn {raw_key, raw_val}, {:ok, acc} ->
      case cast_key(raw_key) do
        {:ok, key} ->
          case validate_value(key, raw_val) do
            {:ok, :drop} -> {:cont, {:ok, acc}}
            {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        :error ->
          {:halt, {:error, "Unknown autonomy key: #{inspect(raw_key)}."}}
      end
    end)
  end

  def validate(_other), do: {:error, "Autonomy must be a map."}

  @doc """
  Normalizes an autonomy map leniently for read paths: converts known atom keys
  to string keys, drops unknown or `nil` keys, and normalizes allowlists.
  """
  @spec normalize(term()) :: map()
  def normalize(nil), do: %{}

  def normalize(map) when is_map(map) and not is_struct(map) do
    Enum.reduce(map, %{}, fn {raw_key, raw_val}, acc ->
      with {:ok, key} <- cast_key(raw_key),
           {:ok, value} when value != :drop <- validate_value(key, raw_val) do
        Map.put(acc, key, value)
      else
        _ -> acc
      end
    end)
  end

  def normalize(_other), do: %{}

  @doc """
  Computes the effective autonomy map by merging defaults, project defaults,
  and per-agent overrides. Any absent or `nil` key on the agent inherits the
  project setting; an explicit value (including `false` or `[]`) overrides it.

  Accepts `%Project{}`, `%Version{}`, plain maps (either `%{autonomy: map}` or
  raw autonomy maps), or `nil` safely.
  """
  @spec effective(Project.t() | map() | nil, Version.t() | map() | nil) :: t()
  def effective(project, agent_version \\ nil) do
    project_map = project |> extract_autonomy() |> normalize()
    agent_map = agent_version |> extract_autonomy() |> normalize()

    @defaults
    |> Map.merge(project_map)
    |> Map.merge(agent_map)
  end

  @doc """
  Whether the owner lets the agents of `project` write over a link that serves the other
  domain alone (`Ontic.Messages.OneDomain`). It is the project's alone: an agent's own
  setting does not count.
  """
  @spec linked_messages?(Project.t()) :: boolean()
  def linked_messages?(%Project{autonomy: autonomy}),
    do: normalize(autonomy)["linked_messages"] == true

  @doc "The name of that switch, for a project that a link for `only` keeps out."
  @spec link_label(:work | :personal) :: String.t()
  def link_label(only), do: "Share with #{only}-only machines"

  @doc """
  Resolves the effective autonomy for a live or persisted session struct (or
  a map containing `:project_id`, `:agent_id`, and optionally `:agent_version_id`).
  """
  @spec for_session(map() | nil) :: t()
  def for_session(nil), do: @defaults

  def for_session(session) when is_map(session) do
    project = load_project(Map.get(session, :project_id))
    version = load_version(Map.get(session, :agent_version_id), Map.get(session, :agent_id))
    effective(project, version)
  end

  @doc """
  Returns whether `autonomy` allows a direct MCP tool call on `server`/`tool`
  with `input`.

  Hard-refuses `slack_usergroups_*`, `relay`, and any server/tool outside the
  opt-in Slack and Jira write scopes.
  """
  @spec allows_mcp?(t() | map() | nil, String.t() | nil, String.t() | nil, map() | nil) ::
          boolean()
  def allows_mcp?(autonomy, server, tool, input \\ %{})

  def allows_mcp?(autonomy, server, tool, input)
      when is_binary(server) and is_binary(tool) do
    eff = effective(autonomy, nil)
    params = if is_map(input), do: input, else: %{}

    case String.downcase(server) do
      "slack" -> allows_slack?(eff, tool, params)
      "jira" -> allows_jira?(eff, tool, params)
      _other -> false
    end
  end

  def allows_mcp?(_autonomy, _server, _tool, _input), do: false

  @doc """
  Returns whether `autonomy` allows an `outbox.draft` (either a `%Hold{}` struct
  or a map describing `kind`, `to`, `thread_ts`, and optional `screen`) to
  auto-approve and dispatch immediately without waiting for owner sign-off.

  Refuses drafts whose secret screen flagged a possible secret or gave no verdict.
  """
  @spec allows_outbox?(t() | map() | nil, Hold.t() | map() | nil) :: boolean()
  def allows_outbox?(autonomy, %Hold{kind: :draft, payload: payload}) when is_map(payload) do
    allows_outbox?(autonomy, payload)
  end

  def allows_outbox?(autonomy, %{} = draft) do
    if flagged_secret?(draft) or unscreened?(draft) do
      false
    else
      kind = field(draft, "kind")
      to = field(draft, "to") || field(draft, "project_key") || field(draft, "issue_key")
      thread_ts = field(draft, "thread_ts")

      case outbox_target(kind, to, thread_ts) do
        {server, tool, input} -> allows_mcp?(autonomy, server, tool, input)
        nil -> false
      end
    end
  end

  def allows_outbox?(_autonomy, _draft), do: false

  @doc """
  Encodes effective autonomy into the exact wire format `mcpd` expects in
  signed Tier B `auto` claims, Tier A `_meta.ontic.auto`, and live
  `POST /ontic/sessions/reconcile` entries.

  Always includes `"scopes"`, `"slack_channels"`, and `"jira_projects"` so an
  empty `%{"scopes" => [], ...}` triggers immediate live revocation in `mcpd`.
  """
  @spec to_mcpd_grants(t() | map() | nil) :: mcpd_grants()
  def to_mcpd_grants(autonomy) do
    eff = effective(autonomy, nil)

    scopes =
      for {key, scope} <- @scope_map, eff[key] == true, do: scope

    %{
      "scopes" => scopes,
      "slack_channels" => eff["slack_channels"],
      "jira_projects" => eff["jira_projects"]
    }
  end

  @doc """
  Concise plain-English 1-liner for `HouseLines` telling an agent what
  external or cross-domain actions it is cleared to perform directly vs stage
  for sign-off.
  """
  @spec summary_line(t() | map() | nil) :: String.t()
  def summary_line(autonomy) do
    eff = effective(autonomy, nil)

    slack =
      [
        eff["slack_reply"] && "replies",
        eff["slack_post"] && "posts",
        eff["slack_react_mark"] && "reactions/read marks"
      ]
      |> Enum.filter(&is_binary/1)

    jira =
      [
        eff["jira_comment"] && "comments",
        eff["jira_transition"] && "transitions",
        eff["jira_edit"] && "issue create/edits"
      ]
      |> Enum.filter(&is_binary/1)

    parts =
      [
        slack != [] && format_scoped("Slack", slack, eff["slack_channels"]),
        jira != [] && format_scoped("Jira", jira, eff["jira_projects"]),
        eff["cross_domain"] && "cross-domain messages/workers",
        eff["routines_auto"] && "activating routines directly",
        eff["outside_agents"] && "outside agent CLIs"
      ]
      |> Enum.filter(&is_binary/1)

    case parts do
      [] ->
        "Autonomy: no direct external writes granted — stage Slack and Jira writes with `outbox_draft`."

      granted ->
        "Autonomy cleared for direct action: #{Enum.join(granted, "; ")}. Other Slack/Jira writes still go through `outbox_draft`."
    end
  end

  ## Slack & Jira matching

  defp allows_slack?(_eff, "slack_usergroups_" <> _, _params), do: false

  defp allows_slack?(eff, "slack_post_message", params) do
    channel = present_string(field(params, "channel_id") || field(params, "channel"))
    thread_ts = present_string(field(params, "thread_ts"))
    flag = if thread_ts, do: "slack_reply", else: "slack_post"
    eff[flag] == true and channel_allowed?(eff["slack_channels"], channel)
  end

  defp allows_slack?(eff, tool, params)
       when tool in ["slack_reaction_add", "slack_reaction_remove", "slack_mark_read"] do
    channel = present_string(field(params, "channel_id") || field(params, "channel"))
    eff["slack_react_mark"] == true and channel_allowed?(eff["slack_channels"], channel)
  end

  defp allows_slack?(_eff, _tool, _params), do: false

  defp allows_jira?(eff, "jira_add_comment", params),
    do:
      eff["jira_comment"] == true and project_allowed?(eff["jira_projects"], jira_project(params))

  defp allows_jira?(eff, "jira_transition_issue", params),
    do:
      eff["jira_transition"] == true and
        project_allowed?(eff["jira_projects"], jira_project(params))

  defp allows_jira?(eff, tool, params) when tool in ["jira_create_issue", "jira_update_issue"],
    do: eff["jira_edit"] == true and project_allowed?(eff["jira_projects"], jira_project(params))

  defp allows_jira?(_eff, _tool, _params), do: false

  defp channel_allowed?([], _channel), do: true
  defp channel_allowed?(allowed, channel) when is_binary(channel), do: channel in allowed
  defp channel_allowed?(_allowed, _channel), do: false

  defp project_allowed?([], _project), do: true

  defp project_allowed?(allowed, project) when is_binary(project) do
    up = String.upcase(project)
    Enum.any?(allowed, &(String.upcase(&1) == up))
  end

  defp project_allowed?(_allowed, _project), do: false

  defp jira_project(params) do
    cond do
      key = present_string(field(params, "project_key") || field(params, "project")) ->
        String.upcase(key)

      issue = present_string(field(params, "issue_key") || field(params, "key")) ->
        case String.split(issue, "-", parts: 2) do
          [prefix, _rest] when prefix != "" -> String.upcase(prefix)
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp outbox_target("slack_reply", to, thread_ts) do
    if present_string(thread_ts) do
      {"slack", "slack_post_message", %{"channel_id" => to, "thread_ts" => thread_ts}}
    end
  end

  defp outbox_target("slack_message", to, _thread_ts),
    do: {"slack", "slack_post_message", %{"channel_id" => to}}

  defp outbox_target("jira_comment", to, _thread_ts),
    do: {"jira", "jira_add_comment", %{"issue_key" => to}}

  defp outbox_target("jira_transition", to, _thread_ts),
    do: {"jira", "jira_transition_issue", %{"issue_key" => to}}

  defp outbox_target("jira_create", to, _thread_ts),
    do: {"jira", "jira_create_issue", %{"project_key" => to}}

  defp outbox_target("jira_update", to, _thread_ts),
    do: {"jira", "jira_update_issue", %{"issue_key" => to}}

  defp outbox_target(_kind, _to, _thread_ts), do: nil

  defp flagged_secret?(draft) do
    screen = field(draft, "screen") || %{}
    flagged = field(screen, "flagged") || []
    is_list(flagged) and flagged != []
  end

  defp unscreened?(draft), do: field(field(draft, "screen") || %{}, "unscreened") == true

  ## Validation & coercion helpers

  defp cast_key(key) when key in @keys, do: {:ok, key}

  defp cast_key(key) when is_atom(key) do
    case Map.fetch(@atom_to_string, key) do
      {:ok, str} -> {:ok, str}
      :error -> :error
    end
  end

  defp cast_key(_key), do: :error

  defp validate_value(_key, nil), do: {:ok, :drop}

  defp validate_value(key, val) when key in @boolean_keys do
    if is_boolean(val),
      do: {:ok, val},
      else: {:error, "#{key} must be a boolean."}
  end

  defp validate_value(key, val) when key in @list_keys do
    cond do
      not is_list(val) ->
        {:error, "#{key} must be a list of strings."}

      length(val) > @max_targets ->
        {:error, "#{key} may contain at most #{@max_targets} entries."}

      true ->
        validate_targets(key, val)
    end
  end

  defp validate_targets(key, list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      if is_binary(item) and String.valid?(item) and not String.match?(item, @control_chars) do
        trimmed = String.trim(item)

        cond do
          trimmed == "" ->
            {:halt, {:error, "#{key} entries must be non-empty strings."}}

          byte_size(trimmed) > @max_target_bytes ->
            {:halt, {:error, "#{key} entries must be at most #{@max_target_bytes} bytes."}}

          true ->
            normalized = if key == "jira_projects", do: String.upcase(trimmed), else: trimmed
            {:cont, {:ok, [normalized | acc]}}
        end
      else
        {:halt, {:error, "#{key} must contain valid non-control strings."}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, acc |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp extract_autonomy(nil), do: %{}
  defp extract_autonomy(%Project{autonomy: map}) when is_map(map), do: map
  defp extract_autonomy(%Version{autonomy: map}) when is_map(map), do: map
  defp extract_autonomy(%{autonomy: map}) when is_map(map), do: map
  defp extract_autonomy(%{"autonomy" => map}) when is_map(map), do: map
  defp extract_autonomy(map) when is_map(map) and not is_struct(map), do: map
  defp extract_autonomy(_other), do: %{}

  defp load_project(nil), do: nil
  defp load_project(id) when is_binary(id), do: Projects.get(id, as: :owner)
  defp load_project(_), do: nil

  defp load_version(_version_id, agent_id) when is_binary(agent_id) do
    case Agents.get(agent_id) do
      nil -> nil
      agent -> Agents.current_version(agent)
    end
  end

  defp load_version(version_id, _agent_id) when is_binary(version_id) do
    Repo.get(Version, version_id)
  end

  defp load_version(_version_id, _agent_id), do: nil

  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        value

      :error ->
        case Enum.find(map, fn {k, _v} -> is_atom(k) and Atom.to_string(k) == key end) do
          {_k, v} -> v
          nil -> nil
        end
    end
  end

  defp present_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present_string(_other), do: nil

  defp format_scoped(service, actions, []), do: "#{service} #{Enum.join(actions, "/")}"

  defp format_scoped(service, actions, allowlist) do
    "#{service} #{Enum.join(actions, "/")} (in #{Enum.join(allowlist, ", ")})"
  end
end
