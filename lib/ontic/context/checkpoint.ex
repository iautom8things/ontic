defmodule Ontic.Context.Checkpoint do
  @moduledoc """
  Structured session continuity checkpoint (`session_checkpoints`): captures
  the working summary, open loops, watch findings, and carried world-memory
  counts when a session rotates, idles, ends, or compacts.

  All free-text fields (`summary`, `open_loops`, `watch_findings`) are
  screened through `Ontic.Secrets` before writing so checkpoints never persist
  raw secrets, while giving fresh sessions and the Inspector Context tab a
  durable memory fallback even if raw transcripts are unavailable or time out.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Secrets}
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @type t :: %__MODULE__{}

  @triggers [:rotate, :idle, :ended, :pre_compact]
  @max_summary_chars 4_000
  @max_items 20
  @max_item_chars 500

  @context_block ~r/<ontic-context\b[^>]*>.*?<\/ontic-context>\s*/is
  @truncated_context_block ~r/\A\s*<ontic-context\b[^>]*>\s*\R\#.*\z/is
  @stray_context_before_punct ~r/[ \t]*`?<\/?ontic-context\b[^>]*>`?(?=[,.;:!?])/iu
  @stray_context_tag ~r/`?<\/?ontic-context\b[^>]*>`?/iu
  @partial_context_tag ~r/\s*<\/?ontic(?:-|[a-z])*\z/iu
  @dispatch_prefix ~r/\[(?:\x{2060})?Ontic:[^\]]*\]\s*/u
  @evidence_section ~r/(?:\A|\R|[ \t]+)\#{1,6}[ \t]+Evidence\b.*?(?=\R(?:[ \t]*\#{1,6}[ \t]+|(?:Goal|Latest request|Latest reply):)|\z)/is

  schema "session_checkpoints" do
    field :session_id, Ecto.UUID
    field :thread_id, Ecto.UUID
    field :agent_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal], default: :work
    field :trigger, Ecto.Enum, values: @triggers
    field :summary, :string
    field :open_loops, {:array, :string}, default: []
    field :watch_findings, {:array, :string}, default: []
    field :carried_stats, :map, default: %{}
    timestamps()
  end

  @doc "Allowed checkpoint triggers."
  @spec triggers() :: [atom()]
  def triggers, do: @triggers

  @doc """
  Records a secret-screened checkpoint for `session` (or an attrs map).

  Options / attrs:
    * `:trigger` — `:rotate | :idle | :ended | :pre_compact` (default `:rotate`)
    * `:summary` — short working summary string (nullable)
    * `:open_loops` — list of short open-loop strings
    * `:watch_findings` — list of short watch/PR finding strings
    * `:carried_stats` — map of world-memory counts
    * `:checkpoint_id` — when set, updates that checkpoint row in place instead of inserting
  """
  @spec record(Session.t() | map(), keyword() | map()) :: {:ok, t()} | {:error, term()}
  def record(session_or_attrs, opts \\ [])

  def record(%Session{} = session, opts) do
    attrs =
      opts
      |> Enum.into(%{})
      |> Map.put_new(:session_id, session.id)
      |> Map.put_new(:thread_id, session.thread_id)
      |> Map.put_new(:agent_id, session.agent_id)
      |> Map.put_new(:project_id, session.project_id)
      |> Map.put_new(:domain, session.domain || :work)
      |> Map.put_new(:trigger, :rotate)

    record(attrs, [])
  end

  def record(%{} = attrs, opts) do
    attrs = Map.merge(attrs, Enum.into(opts, %{}))

    with {:ok, trigger} <- normalize_trigger(attrs[:trigger] || attrs["trigger"] || :rotate),
         {:ok, domain} <- normalize_domain(attrs[:domain] || attrs["domain"] || :work),
         {:ok, summary} <-
           screen_optional(attrs[:summary] || attrs["summary"], @max_summary_chars),
         {:ok, open_loops} <- screen_list(attrs[:open_loops] || attrs["open_loops"] || []),
         {:ok, watch_findings} <-
           screen_list(attrs[:watch_findings] || attrs["watch_findings"] || []) do
      stats = normalize_stats(attrs[:carried_stats] || attrs["carried_stats"] || %{})

      fields = %{
        session_id: attrs[:session_id] || attrs["session_id"],
        thread_id: attrs[:thread_id] || attrs["thread_id"],
        agent_id: attrs[:agent_id] || attrs["agent_id"],
        project_id: attrs[:project_id] || attrs["project_id"],
        domain: domain,
        trigger: trigger,
        summary: summary,
        open_loops: open_loops,
        watch_findings: watch_findings,
        carried_stats: stats
      }

      case attrs[:checkpoint_id] || attrs["checkpoint_id"] do
        id when is_binary(id) ->
          case Repo.get(__MODULE__, id) do
            %__MODULE__{} = existing ->
              existing
              |> Ecto.Changeset.change(%{
                summary: summary || existing.summary,
                open_loops: if(open_loops == [], do: existing.open_loops, else: open_loops),
                watch_findings:
                  if(watch_findings == [], do: existing.watch_findings, else: watch_findings),
                carried_stats: Map.merge(existing.carried_stats || %{}, stats)
              })
              |> Repo.update()

            nil ->
              Repo.insert(struct(__MODULE__, fields))
          end

        _ ->
          Repo.insert(struct(__MODULE__, fields))
      end
    end
  end

  @doc """
  The newest checkpoint for a thread (`thread_id`, `%Thread{}`, `{:thread, id}`),
  or canonical agent chat (`{:chat, agent_id}` / `{:agent, agent_id}`).

  Options:
    * `:domain` — when `:work`, restricts to work-domain checkpoints only.
    * `:at` — when set, restricts to checkpoints inserted at or before `at`.
  """
  @spec latest_for_thread(term(), keyword()) :: t() | nil
  def latest_for_thread(target, opts \\ [])
  def latest_for_thread(nil, _opts), do: nil
  def latest_for_thread(%Thread{id: id}, opts), do: latest_for_thread(id, opts)
  def latest_for_thread({:thread, id}, opts), do: latest_for_thread(id, opts)

  def latest_for_thread({kind, agent_id}, opts)
      when kind in [:chat, :agent] and is_binary(agent_id) do
    case Ecto.UUID.cast(agent_id) do
      {:ok, uuid} ->
        from(c in __MODULE__,
          where: c.agent_id == ^uuid and is_nil(c.thread_id),
          order_by: [desc: c.inserted_at, desc: c.updated_at],
          limit: 1
        )
        |> scope_opts(opts)
        |> Repo.one()

      :error ->
        nil
    end
  end

  def latest_for_thread(thread_id, opts) when is_binary(thread_id) do
    case Ecto.UUID.cast(thread_id) do
      {:ok, uuid} ->
        from(c in __MODULE__,
          where: c.thread_id == ^uuid,
          order_by: [desc: c.inserted_at, desc: c.updated_at],
          limit: 1
        )
        |> scope_opts(opts)
        |> Repo.one()

      :error ->
        nil
    end
  end

  def latest_for_thread(_other, _opts), do: nil

  @doc "The newest checkpoint for `project` (struct or UUID string)."
  @spec latest_for_project(Project.t() | String.t() | nil, keyword()) :: t() | nil
  def latest_for_project(project, opts \\ [])
  def latest_for_project(nil, _opts), do: nil
  def latest_for_project(%Project{id: id}, opts), do: latest_for_project(id, opts)

  def latest_for_project(project_id, opts) when is_binary(project_id) do
    case Ecto.UUID.cast(project_id) do
      {:ok, uuid} ->
        from(c in __MODULE__,
          where: c.project_id == ^uuid,
          order_by: [desc: c.inserted_at, desc: c.updated_at],
          limit: 1
        )
        |> scope_opts(opts)
        |> Repo.one()

      :error ->
        nil
    end
  end

  def latest_for_project(_other, _opts), do: nil

  @doc "The newest checkpoint recorded for `session_id`."
  @spec latest_for_session(String.t() | nil, keyword()) :: t() | nil
  def latest_for_session(session_id, opts \\ [])
  def latest_for_session(nil, _opts), do: nil

  def latest_for_session(session_id, opts) when is_binary(session_id) do
    case Ecto.UUID.cast(session_id) do
      {:ok, uuid} ->
        from(c in __MODULE__,
          where: c.session_id == ^uuid,
          order_by: [desc: c.inserted_at, desc: c.updated_at],
          limit: 1
        )
        |> scope_opts(opts)
        |> Repo.one()

      :error ->
        nil
    end
  end

  def latest_for_session(_other, _opts), do: nil

  defp scope_opts(query, opts) do
    query
    |> then(fn q ->
      case Keyword.get(opts, :domain) do
        :work -> from(c in q, where: c.domain == :work)
        _ -> q
      end
    end)
    |> then(fn q ->
      case Keyword.get(opts, :at) do
        %DateTime{} = at -> from(c in q, where: c.inserted_at <= ^at)
        _ -> q
      end
    end)
  end

  defp normalize_trigger(t) when t in @triggers, do: {:ok, t}

  defp normalize_trigger(t) when is_binary(t) do
    case t do
      "rotate" -> {:ok, :rotate}
      "idle" -> {:ok, :idle}
      "ended" -> {:ok, :ended}
      "pre_compact" -> {:ok, :pre_compact}
      _ -> {:error, :invalid_trigger}
    end
  end

  defp normalize_trigger(_), do: {:error, :invalid_trigger}

  defp normalize_domain(d) when d in [:work, :personal], do: {:ok, d}
  defp normalize_domain("work"), do: {:ok, :work}
  defp normalize_domain("personal"), do: {:ok, :personal}
  defp normalize_domain(_), do: {:error, :invalid_domain}

  @doc """
  Sanitizes free text for a checkpoint into a single clean line: strips
  `<ontic-context>...</ontic-context>` blocks and stray `<ontic-context>` tags,
  strips internal `[Ontic: ...]` dispatch prefixes, strips `## Evidence`
  sections, and collapses excess whitespace.
  """
  @spec sanitize_text(String.t() | nil) :: String.t()
  def sanitize_text(nil), do: ""

  def sanitize_text(text) when is_binary(text) do
    text
    |> strip_artifacts()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  def sanitize_text(_other), do: ""

  @doc """
  Sanitizes checkpoint summary text while preserving intentional line breaks
  between sections (such as `Goal:`, `Latest request:`, `Latest reply:`),
  stripping `<ontic-context>` blocks/tags, `[Ontic: ...]` prefixes, and
  `## Evidence` sections, and collapsing excess whitespace.
  """
  @spec sanitize_multiline(String.t() | nil) :: String.t()
  def sanitize_multiline(nil), do: ""

  def sanitize_multiline(text) when is_binary(text) do
    text
    |> strip_artifacts()
    |> String.split(~r/\R/u)
    |> Enum.map(&(&1 |> String.replace(~r/[ \t]+/u, " ") |> String.trim()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  def sanitize_multiline(_other), do: ""

  @doc """
  Truncates `text` to at most `max` graphemes at a clean sentence or word
  boundary, never mid-tag or mid-word, and without doubling trailing periods
  before an ellipsis.
  """
  @spec truncate(String.t(), pos_integer()) :: String.t()
  def truncate(text, max) when is_binary(text) and is_integer(max) and max > 0 do
    text = String.trim(text)

    if String.length(text) <= max do
      text
    else
      budget = max(max - 1, 1)
      prefix = text |> String.slice(0, budget) |> strip_trailing_open_tag()

      case sentence_boundary(prefix, max) do
        {:ok, sentence} ->
          sentence

        :none ->
          next_char = String.at(text, String.length(prefix))

          cut =
            if next_char in [nil, " ", "\t", "\n", "\r"] do
              prefix
            else
              word_boundary(prefix)
            end

          case trim_trailing_punctuation(cut) do
            "" ->
              text
              |> String.slice(0, budget)
              |> String.trim_trailing()
              |> Kernel.<>("…")

            clean ->
              clean <> "…"
          end
      end
    end
  end

  defp strip_artifacts(text) do
    text
    |> String.replace(@context_block, "")
    |> String.replace(@truncated_context_block, "")
    |> String.replace(@stray_context_before_punct, "")
    |> String.replace(@stray_context_tag, " ")
    |> String.replace(@partial_context_tag, "")
    |> String.replace(@dispatch_prefix, "")
    |> String.replace(@evidence_section, "")
  end

  defp strip_trailing_open_tag(prefix) do
    Regex.replace(~r/\s*<[a-zA-Z\/][^>]*\z/u, prefix, "")
  end

  defp sentence_boundary(prefix, max) do
    min_len = div(max * 3, 5)

    ~r/(?<!\.)[.!?](?=\s|\z)/u
    |> Regex.scan(prefix, return: :index)
    |> List.last()
    |> case do
      [{byte_offset, byte_len}] ->
        candidate = prefix |> binary_part(0, byte_offset + byte_len) |> String.trim()

        if String.length(candidate) >= min_len and String.length(candidate) <= max do
          {:ok, candidate}
        else
          :none
        end

      nil ->
        :none
    end
  end

  defp word_boundary(prefix) do
    if String.match?(prefix, ~r/\s/u) do
      String.replace(prefix, ~r/\s+\S*\z/u, "")
    else
      prefix
    end
  end

  defp trim_trailing_punctuation(text) do
    String.replace(text, ~r/[\s.,;:!?—–\-…]+$/u, "")
  end

  defp screen_optional(nil, _limit), do: {:ok, nil}

  defp screen_optional(text, limit) when is_binary(text) do
    cleaned = text |> sanitize_multiline() |> truncate(limit)

    if cleaned == "" do
      {:ok, nil}
    else
      screen_text(cleaned)
    end
  end

  defp screen_optional(_other, _limit), do: {:ok, nil}

  defp screen_list(items) when is_list(items) do
    cleaned =
      items
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&(&1 |> sanitize_text() |> truncate(@max_item_chars)))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()
      |> Enum.take(@max_items)

    case cleaned do
      [] ->
        {:ok, []}

      list ->
        Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
          case screen_text(item) do
            {:ok, safe} -> {:cont, {:ok, [safe | acc]}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
        |> case do
          {:ok, acc} -> {:ok, Enum.reverse(acc)}
          error -> error
        end
    end
  end

  defp screen_list(_other), do: {:ok, []}

  defp screen_text(text) do
    case Secrets.screen(text) do
      :clean -> {:ok, text}
      {:found, findings} -> {:ok, Secrets.redact(text, findings)}
      {:error, _reason} -> {:error, :secret_scan_unavailable}
    end
  end

  defp normalize_stats(stats) when is_map(stats) do
    Map.new(stats, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_stats(_other), do: %{}
end
