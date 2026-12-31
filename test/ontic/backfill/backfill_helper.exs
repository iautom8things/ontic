defmodule Ontic.BackfillHelper do
  @moduledoc """
  A world for the backfill and sources tests: synthetic archives imported
  through `Ontic.Archive.import/2`, the fake agent-usage in test/support/bin
  first on the PATH of `Ontic.Backfill.Headroom`, runs and
  chunks written straight through the ledger for the merge tests, and a
  fake extractor (`Ontic.BackfillHelper.FakeExtractor`) that writes
  candidates through `candidates.propose` the way an extractor session's
  tool calls do. Tests using it run async: false.
  """
  import Ontic.ToolsHelpers, only: [put_env: 2]

  alias Ontic.{Archive, Handover, Ledger, Ontology, Paths, Repo, Sources}
  alias Ontic.Backfill.{Candidate, Chunk, Run}

  @fake_bin Path.expand("../../support/bin", __DIR__)

  def fake_bin, do: @fake_bin

  @doc """
  Creates a fresh isolated work project with its own PM and extractor agents
  plus private `:state` and `:downloads` paths (unless `keep_paths: true`),
  so async tests never contend on the pre-committed `triage` row or directories.
  """
  def fresh_project!(opts \\ []) do
    s = Ontic.ToolsHelpers.seed!()
    u = System.unique_integer([:positive])

    unless Keyword.get(opts, :keep_paths, false) do
      root = Ontic.TestTmp.dir!("bf-#{u}")
      paths = Ontic.Env.get(Ontic.Paths, [])

      Ontic.TestEnv.put(
        Ontic.Paths,
        paths
        |> Keyword.put(:state, Path.join(root, "state"))
        |> Keyword.put(:downloads, Path.join(root, "downloads"))
      )
    end

    {:ok, project} =
      Ontic.Projects.create(:owner, %{
        name: "Workspace #{u}",
        slug: "triage-#{u}",
        domain: :work,
        handover_from: Keyword.get(opts, :handover_from)
      })

    pm_v = Ontic.Agents.current_version(s.pm)
    ext_v = Ontic.Agents.current_version(s.extractor)

    {:ok, %{agent: pm}} =
      Ontic.Agents.create(:owner, %{
        # A 16-byte slug casts as a raw UUID when the counter reaches six digits.
        slug: "triage-pm-fixture-#{u}",
        name: "Triage PM",
        kind: :chat,
        project_id: project.id,
        harness: pm_v.harness,
        model: pm_v.model,
        profile: pm_v.profile,
        permission: pm_v.permission,
        tools: pm_v.tools
      })

    {:ok, %{agent: extractor}} =
      Ontic.Agents.create(:owner, %{
        slug: "triage-ext-#{u}",
        name: "Triage Extractor",
        kind: s.extractor.kind,
        project_id: project.id,
        harness: ext_v.harness,
        model: ext_v.model,
        profile: ext_v.profile,
        permission: ext_v.permission,
        tools: ext_v.tools
      })

    {:ok, project} = Ontic.Projects.update(:owner, project, %{lead_agent_id: pm.id})
    %{s | triage: project, pm: pm, extractor: extractor}
  end

  @doc "The fake agent-usage prints `row` for Ontic.Backfill.Headroom."
  def headroom!(row) do
    out = Path.join(Ontic.TestTmp.dir!("usage"), "headroom.json")
    File.write!(out, Jason.encode!(row))

    put_env(Ontic.Backfill.Headroom,
      env: [{"PATH", @fake_bin <> ":/usr/bin:/bin"}, {"FAKE_AGENT_USAGE_OUT", out}]
    )
  end

  @doc "Claude work has headroom."
  def room! do
    headroom!(%{
      "profile" => "work",
      "state" => "ok",
      "left_percent" => 80.0,
      "ends_at" => "2026-12-09T12:59:59Z",
      "tool" => "claude"
    })
  end

  @doc "A record uuid for record n, a plain v4-shaped uuid."
  def uuid(n), do: "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

  @doc """
  A Claude record. Options: `:role` (user or assistant), `:at` (its
  timestamp), `:uuid` and `:extra` (more keys).
  """
  def record(n, content, opts \\ []) do
    role = Keyword.get(opts, :role, if(rem(n, 2) == 1, do: "user", else: "assistant"))

    Map.merge(
      %{
        "type" => role,
        "uuid" => Keyword.get(opts, :uuid, uuid(n)),
        "parentUuid" => if(n > 1, do: uuid(n - 1)),
        "timestamp" =>
          DateTime.to_iso8601(
            Keyword.get(opts, :at, DateTime.add(~U[2026-10-20 09:00:00Z], n * 60))
          ),
        "message" => %{"role" => role, "content" => content}
      },
      Keyword.get(opts, :extra, %{})
    )
  end

  @doc "Imports `records` as the project's archive in one file named `name`."
  def archive!(project, records, name \\ "s1.jsonl") do
    dir = Paths.downloads_dir()
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{System.unique_integer([:positive])}-#{name}")
    File.write!(path, Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n")))
    {:ok, archive} = Archive.import(project, [path])
    archive
  end

  @doc "Saves `n` eval questions for the project; `texts` overrides some by number."
  def questions!(project, n \\ 10, texts \\ %{}) do
    all =
      for i <- 1..n//1, into: %{}, do: {i, Map.get(texts, i, "Question #{i} about the poller?")}

    {:ok, _} = Handover.save_questions(:owner, project, all)
    :ok
  end

  @doc "A source list proposed by `actor` and approved by Owner."
  def approved_sources!(project, sources \\ nil, actor \\ {:system, :test}) do
    sources =
      sources || [%{"kind" => "artifacts", "name" => notes!(), "reason" => "The field notes"}]

    {:ok, list} = Sources.propose_list(actor, project, sources)
    {:ok, list} = Sources.approve_list(:owner, list.item_id)
    list
  end

  @doc "A tmp directory holding one field-notes file, an artifact location."
  def notes! do
    dir = Ontic.TestTmp.dir!("notes")
    File.write!(Path.join(dir, "triage.md"), "Field notes: the poller runs every 15 minutes.")
    dir
  end

  @doc "Approves the value link kinds the backfill scenarios use."
  def link_kinds! do
    for {key, cardinality} <- [
          {"poll_interval", :one},
          {"owner", :one},
          {"blocked_on", :many},
          {"depends_on", :many}
        ] do
      {:ok, _} =
        Ontology.propose_link_kind(:owner, %{
          key: key,
          label: String.replace(key, "_", " "),
          object: :value,
          cardinality: cardinality
        })
    end

    :ok
  end

  @doc """
  Runs every backfill job in the test process: the start jobs on the
  default queue first, then the chunk jobs and the jobs they enqueue.
  """
  def drain! do
    Oban.drain_queue(queue: :default)
    Oban.drain_queue(queue: :backfill, with_recursion: true, with_scheduled: false)
  end

  @doc """
  Starts the project's backfill and runs its start job in the test
  process, as Oban would: the run as the job left it, with its chunks
  inserted and their jobs enqueued.
  """
  def started_run!(project) do
    {:ok, run} = Ontic.Backfill.start(project)
    %{failure: 0, discard: 0, cancelled: 0} = Oban.drain_queue(queue: :default)
    Repo.reload!(run)
  end

  @doc "A run for the project, written straight through the ledger."
  def run!(project) do
    system!(fn ->
      Repo.insert!(%Run{project_id: project.id, started_at: DateTime.utc_now(), status: :running})
    end)
  end

  @doc """
  A chunk of `run`, running at attempt 1 unless `attrs` says otherwise.
  `items` are `{id, at}` pairs, or `{id, at, locator}` for a source chunk.
  """
  def chunk!(run, source, n, items, attrs \\ %{}) do
    items =
      for item <- items do
        case item do
          {id, at} ->
            %{"id" => id, "at" => DateTime.to_iso8601(at)}

          {id, at, locator} ->
            %{"id" => id, "at" => DateTime.to_iso8601(at), "locator" => locator}
        end
      end

    system!(fn ->
      Repo.insert!(
        struct!(
          Chunk,
          Map.merge(
            %{
              run_id: run.id,
              project_id: run.project_id,
              source: source,
              n: n,
              items: items,
              status: :running,
              attempts: 1,
              record_count: length(items)
            },
            Map.new(attrs)
          )
        )
      )
    end)
  end

  @doc "Sets a chunk's status."
  def status!(chunk, status) do
    system!(fn -> chunk |> Ecto.Changeset.change(status: status) |> Repo.update!() end)
  end

  @doc """
  A pending candidate of `chunk` citing item `from`, written straight
  through the ledger. `attrs` takes subject (default Support triage),
  subject_kind (default project), predicate, value, object_kind,
  valid_from, equivalents and excerpt.
  """
  def candidate!(chunk, from, attrs) do
    attrs = Map.new(attrs)
    item = Chunk.item(chunk, from) || raise "no item #{from} in chunk #{chunk.n}"

    locator =
      if chunk.source == :archive,
        do: %{"archive_id" => chunk.archive_id || Ontic.DataCase.own("a-test"), "uuid" => from},
        else: item["locator"]

    system!(fn ->
      Repo.insert!(%Candidate{
        run_id: chunk.run_id,
        project_id: chunk.project_id,
        chunk_id: chunk.id,
        attempt: chunk.attempts,
        source_kind: Chunk.source_kind(chunk),
        locator: locator,
        observed_at: Ontic.Backfill.Records.parse_time(item["at"]),
        subject: Map.get(attrs, :subject, "Support triage"),
        subject_kind: Map.get(attrs, :subject_kind, "project"),
        predicate: Map.fetch!(attrs, :predicate),
        value: Map.fetch!(attrs, :value),
        object_kind: attrs[:object_kind],
        valid_from: Ontic.Backfill.Records.usec(attrs[:valid_from]),
        equivalents: Map.get(attrs, :equivalents, []),
        excerpt: attrs[:excerpt]
      })
    end)
  end

  @doc "Runs a write as the backfill system actor."
  def system!(fun) do
    {:ok, {_change, result}} =
      Ledger.transact({:system, :test}, "Test setup", fn _ -> {:ok, fun.()} end)

    result
  end
end

defmodule Ontic.BackfillHelper.FakeExtractor do
  @moduledoc """
  A fake `Ontic.Backfill.Extractor`: each start writes an extractor session
  record of the Backfill extractor and tells the test, and each run calls
  the test's script with the chunk and the session's call context, so the
  script writes candidates through `Ontic.Tools.call/3` as an extractor's
  tool calls would, and answers what the turn ended with.

  Configure it with `put_env(Ontic.BackfillHelper.FakeExtractor, test: pid,
  script: fn chunk, ctx -> :ok end)`.
  """
  @behaviour Ontic.Backfill.Extractor

  alias Ontic.Backfill.Candidates
  alias Ontic.Sessions.Session

  @impl Ontic.Backfill.Extractor
  def start(agent, chunk) do
    session =
      Ontic.ToolsHelpers.session!(agent, %{kind: :extractor, project_id: chunk.project_id})

    notify({:extractor_started, chunk.id, session.id})
    {:ok, session.id}
  end

  @impl Ontic.Backfill.Extractor
  def run(session_id, prompt, _opts) do
    notify({:extractor_prompt, session_id, prompt})
    chunk = Candidates.chunk_for_session(session_id)
    ctx = Ontic.ToolsHelpers.ctx(Ontic.Repo.get!(Session, session_id))
    script = Keyword.get(config(), :script, fn _chunk, _ctx -> :ok end)
    script.(chunk, ctx)
  end

  @impl Ontic.Backfill.Extractor
  def close(_session_id), do: :ok

  @doc "Proposes a candidate as the session in `ctx`."
  def propose(ctx, args), do: Ontic.Tools.call(ctx, "candidates.propose", args)

  defp notify(message) do
    if pid = Keyword.get(config(), :test), do: send(pid, message)
  end

  defp config, do: Ontic.Env.get(__MODULE__, [])
end

defmodule Ontic.BackfillHelper.CutShortOn do
  @moduledoc """
  A secret-scan cut short twice on any text that holds the marker in
  `config :ontic, Ontic.BackfillHelper.CutShortOn, marker: "..."`, and clean
  on every other text, so a test can fail one write's screen and no other.
  """
  @behaviour Ontic.Secrets

  @impl Ontic.Secrets
  def screen(text, _opts) do
    marker = Keyword.fetch!(Ontic.Env.get(__MODULE__, []), :marker)

    if String.contains?(text, marker),
      do: {:error, {:unfinished, "secret-scan was cut short"}},
      else: :clean
  end
end

defmodule Ontic.BackfillHelper.FakeMcpd do
  @moduledoc """
  A fake `Ontic.Mcpd.Client`: it tells the test about each call and answers
  with the text the test's `answer` function gives, wrapped as mcpd wraps a
  tools/call result. Configure it with `put_env(Ontic.BackfillHelper.FakeMcpd,
  test: pid, answer: fn tool, args -> {:ok, text} end)` and
  `put_env(Ontic.Mcpd.Client, impl: Ontic.BackfillHelper.FakeMcpd)`.
  """
  @behaviour Ontic.Mcpd.Client

  @impl Ontic.Mcpd.Client
  def call_tool(_mount, tool, args, _opts) do
    config = Ontic.Env.get(__MODULE__, [])
    if pid = config[:test], do: send(pid, {:mcpd_call, tool, args})

    case Keyword.fetch!(config, :answer).(tool, args) do
      {:ok, text} ->
        {:ok, %{"content" => [%{"type" => "text", "text" => text}], "isError" => false}}

      {:error, why} ->
        {:error, why}
    end
  end

  # The backfill reads only through call_tool; the card API answers that it
  # is not faked here.
  @impl Ontic.Mcpd.Client
  def submit(_draft_id, _short_name, _payload, _meta, _opts),
    do: {:error, {:broken, "FakeMcpd fakes only read tools."}}

  @impl Ontic.Mcpd.Client
  def list_cards(_opts), do: {:error, {:failing, "FakeMcpd fakes only read tools."}}

  @impl Ontic.Mcpd.Client
  def decide(_body, _opts), do: {:error, {:failing, "FakeMcpd fakes only read tools."}}

  @impl Ontic.Mcpd.Client
  def outcome(_ref, _opts), do: {:error, {:failing, "FakeMcpd fakes only read tools."}}

  @impl Ontic.Mcpd.Client
  def close_session(_sid, _body, _opts),
    do: {:error, {:failing, "FakeMcpd fakes only read tools."}}

  @impl Ontic.Mcpd.Client
  def reconcile_sessions(_body, _opts),
    do: {:error, {:failing, "FakeMcpd fakes only read tools."}}

  @impl Ontic.Mcpd.Client
  def events_probe(_opts), do: {:error, {:failing, "FakeMcpd fakes only read tools."}}

  @impl Ontic.Mcpd.Client
  def events_read(_body, _opts), do: {:error, {:failing, "FakeMcpd fakes only read tools."}}

  @doc "Messages `[{user, ts, text}]` in mcpd's full Slack layout."
  def slack(messages) do
    "conversations.history count=#{length(messages)} has_more=false\n\n" <>
      Enum.map_join(messages, "\n\n", fn {user, ts, text} ->
        "─── @#{user}  ts=#{ts} ───\n#{text}"
      end)
  end
end

defmodule Ontic.BackfillHelper.FakeBw do
  @moduledoc """
  A fake `Ontic.Bw` implementation whose `list` prints the tickets the test
  put in `config :ontic, Ontic.BackfillHelper.FakeBw, tickets: [...]`.
  """
  @behaviour Ontic.Bw

  @impl Ontic.Bw
  def run(["registry", "list", "--json"]), do: {:ok, "[]"}

  def run(["-C", _board, "list" | _]),
    do: {:ok, Jason.encode!(Keyword.get(Ontic.Env.get(__MODULE__, []), :tickets, []))}

  def run(["-C", _board, "show", id | _]) do
    tickets = Keyword.get(Ontic.Env.get(__MODULE__, []), :tickets, [])

    case Enum.find(tickets, &(&1["id"] == id)) do
      nil -> {:error, "no ticket #{id}"}
      ticket -> {:ok, Jason.encode!(ticket)}
    end
  end

  @impl Ontic.Bw
  def url(_board, _id), do: :bare
end
