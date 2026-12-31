defmodule Ontic.FakeHarness do
  @moduledoc """
  The `Ontic.Harness` module for test/support/fake_harness/fake_harness, the
  fake executable the runtime tests run under erlexec with no model call.

  `setup/1` points the runtime at it for one test: a tmp shim directory
  whose claude, codex and agy link to the fake, a tmp profile registry, a
  start log, and this module for every harness. `starts/1`, `prompts/1`
  and `entries/2` read the log back.

  `config :ontic, Ontic.FakeHarness` sets `:resumable` (default true),
  `:exit_reason` (the end reason of a non-zero exit, default crashed),
  `:history` (the messages `history/1` returns for a pointer with an id,
  default none), `:histories` (the same per harness session id, which wins), `:turn_started` (false drops the fake's turn_started, as
  Claude, Codex and ACP stamp none on a prompted turn; default true),
  `:answers` (false drops the fake's session_started, as before Claude's first
  answer; default true),
  `:told` (true gives the fake the session's instructions, for `!told`),
  `:subagents` (what `subagent_history/3` answers per work id, a result or a
  function giving one; any other id is gone) and `:test_pid` (gets
  `{:fake_harness, :mcp_status}` for each MCP refresh).
  """
  @behaviour Ontic.Harness

  alias Ontic.Harness.Command

  # Expanded when a test runs. A new worktree starts with a build copied from another
  # one, and a path fixed at compile time would point into that one.
  @executable "test/support/fake_harness/fake_harness"

  @doc "The fake executable."
  def executable, do: Path.expand(@executable)

  # When a running turn takes a message: a test sets `:steers`, and without it
  # every message waits for the turn's end.
  @impl Ontic.Harness
  def steers, do: Keyword.get(config(), :steers)

  @impl Ontic.Harness
  def argv(launch) do
    resume = if launch.resume_id, do: ["--resume", launch.resume_id], else: []

    told =
      if Keyword.get(config(), :told, false),
        do: ["--append-system-prompt", launch.instructions],
        else: []

    launch.argv ++ told ++ resume
  end

  @impl Ontic.Harness
  def handshake(_launch) do
    case Keyword.get(config(), :codex_skills) do
      nil -> {[], %{}}
      skills -> {[], %{skills: skills}}
    end
  end

  @impl Ontic.Harness
  def handle_line(line, state) do
    case Jason.decode(line) do
      {:ok, %{"event" => "ready"}} ->
        {data, state} = Map.pop!(state, :buffered_prompt)
        {[], [data], state}

      {:ok, %{"event" => "big"}} ->
        hash = :crypto.hash(:sha256, line) |> Base.encode16(case: :lower)
        {[{:notice, %{text: "big #{byte_size(line)} #{hash}"}}], [], state}

      {:ok, %{"event" => event} = data} ->
        {List.wrap(event(event, data)), [], state}

      _ ->
        {[], [], state}
    end
  end

  defp event("steer_result", d),
    do: {:steer_result, %{message_id: d["id"], accepted: d["accepted"]}}

  defp event("session_started", d) do
    if Keyword.get(config(), :answers, true),
      do:
        {:session_started,
         %{harness_session_id: d["harness_session_id"], model: d["model"], version: d["version"]}},
      else: []
  end

  defp event("turn_started", d) do
    if Keyword.get(config(), :turn_started, true),
      do: {:turn_started, %{turn: d["turn"], by: :owner}},
      else: []
  end

  defp event("thinking_delta", d),
    do: {:thinking_delta, %{message_id: d["message_id"], text: d["text"]}}

  defp event("text_delta", d), do: {:text_delta, %{message_id: d["message_id"], text: d["text"]}}

  defp event("message_done", d),
    do: {:message_done, %{message_id: d["message_id"], role: :assistant}}

  defp event("tool_started", d),
    do:
      {:tool_started,
       %{call_id: d["call_id"], name: d["name"], kind: :tool, summary: d["summary"] || ""}
       |> raw(:input, d["input"])}

  # `content` takes a tool result's blocks, so an image block reaches the
  # session as a harness's Read of a picture does.
  defp event("tool_updated", d),
    do:
      {:tool_updated,
       %{call_id: d["call_id"], status: status(d["status"]), summary: d["summary"] || ""}
       |> raw(:output, d["output"])
       |> Ontic.Attachments.with_sources(Ontic.Attachments.image_sources(d["content"]))}

  defp event("approval_requested", d),
    do:
      {:approval_requested,
       %{request_id: d["request_id"], call_id: d["call_id"], tool: d["tool"], input_summary: ""}
       |> raw(:work_id, d["work_id"])}

  defp event("approval_resolved", d),
    do:
      {:approval_resolved,
       %{request_id: d["request_id"], decision: decision(d["decision"]), by: :owner}}

  defp event("foreign_servers", d), do: {:foreign_servers, %{servers: d["servers"]}}
  defp event("notice", d), do: {:notice, %{text: d["text"]}}

  defp event("work_started", d) do
    info = %{
      work_id: d["work_id"],
      name: d["name"],
      agent_type: d["agent_type"],
      call_id: d["call_id"],
      background?: d["background"]
    }

    {:work_started, present(info)}
  end

  defp event("work_updated", d) do
    info = %{
      work_id: d["work_id"],
      tokens: d["tokens"],
      tool_uses: d["tool_uses"],
      last_action: d["last_action"]
    }

    {:work_updated, present(info)}
  end

  defp event("work_done", d) do
    info = %{
      work_id: d["work_id"],
      status: work_status(d["status"]),
      summary: d["summary"],
      tokens: d["tokens"],
      tool_uses: d["tool_uses"],
      duration_ms: d["duration_ms"]
    }

    {:work_done, present(info)}
  end

  defp event("job_started", d) do
    info = %{
      job_id: d["job_id"],
      kind: d["kind"],
      shows: d["shows"] && String.to_existing_atom(d["shows"]),
      name: d["name"],
      command: d["command"],
      call_id: d["call_id"],
      every: d["every"]
    }

    {:job_started, present(info)}
  end

  defp event("job_done", d) do
    info = %{
      job_id: d["job_id"],
      status: d["status"] && work_status(d["status"]),
      summary: d["summary"]
    }

    {:job_done, present(info)}
  end

  defp event("usage", %{"model" => model}), do: {:usage, %{model: model, model_confirmed: true}}
  defp event("usage", d), do: {:usage, %{input: d["input"], output: d["output"]}}
  defp event("turn_done", d), do: {:turn_done, %{turn: d["turn"], stop: stop(d["stop"])}}

  defp event("turn_failed", d) do
    reset_at =
      case DateTime.from_iso8601(d["reset_at"] || "") do
        {:ok, at, _} -> at
        _ -> nil
      end

    {:turn_failed,
     %{turn: d["turn"], reason: failure(d["reason"]), reset_at: reset_at, detail: ""}}
  end

  defp event("commands", d), do: {:commands, %{entries: d["entries"] || []}}

  defp event("mcp_status", d),
    do: {:mcp_status, %{servers: Enum.map(d["servers"] || [], &server/1)}}

  defp event(_other, _d), do: []

  defp server(s) do
    %{
      name: s["name"],
      status: String.to_existing_atom(s["status"]),
      tools: s["tools"],
      error: s["error"]
    }
  end

  # A fixture line may carry the raw input and output a real harness hands
  # the session.
  defp present(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp raw(info, _key, nil), do: info
  defp raw(info, key, value), do: Map.put(info, key, value)

  defp status("completed"), do: :completed
  defp status("failed"), do: :failed
  defp status(_), do: :running

  defp work_status("failed"), do: :failed
  defp work_status("stopped"), do: :stopped
  defp work_status(_), do: :completed

  defp decision("deny"), do: :deny
  defp decision(_), do: :allow

  defp stop("cancelled"), do: :cancelled
  defp stop(_), do: :end_turn

  defp failure("quota"), do: :quota
  defp failure("login_expired"), do: :login_expired
  defp failure(_), do: :error

  @impl Ontic.Harness
  def command({:unsteer, id}, state), do: write(%{type: "unsteer", id: id}, state)

  def command({:steer, prompt}, state),
    do: write(%{type: "steer", id: prompt.message_id, text: Command.text(prompt)}, state)

  def command({:prompt, prompt}, state) do
    text =
      case state[:skills] do
        nil ->
          Command.text(prompt)

        skills ->
          params = Ontic.Harness.Codex.turn_params(prompt, %{thread: "fake", skills: skills})
          Enum.map_join(params["input"], "", &(&1["text"] || ""))
      end

    {:write, data, state} =
      write(%{type: "prompt", id: prompt.message_id, text: text}, state)

    if Keyword.get(config(), :delay_ready, false),
      do: {:write, [], Map.put(state, :buffered_prompt, data)},
      else: {:write, data, state}
  end

  # A question's answers log as `{"answers": ...}` in the decision.
  def command({:approval, request_id, {:answers, answers}, note}, state),
    do: command({:approval, request_id, %{answers: answers}, note}, state)

  def command({:approval, request_id, decision, note}, state),
    do: write(%{type: "approval", request_id: request_id, decision: decision, note: note}, state)

  def command({:permission_mode, mode}, state),
    do: write(%{type: "permission_mode", mode: mode}, state)

  def command(:cancel, state), do: write(%{type: "cancel"}, state)
  def command(:close, state), do: write(%{type: "close"}, state)

  def command(:mcp_status, state) do
    if pid = Keyword.get(config(), :test_pid), do: send(pid, {:fake_harness, :mcp_status})
    write(%{type: "mcp_status"}, state)
  end

  defp write(map, state), do: {:write, [Jason.encode!(map), "\n"], state}

  @impl Ontic.Harness
  def classify_exit(_status, _stderr, _state), do: Keyword.get(config(), :exit_reason, :crashed)

  @impl Ontic.Harness
  def resumable?(%{"id" => id}) when is_binary(id), do: Keyword.get(config(), :resumable, true)
  def resumable?(_pointer), do: false

  @impl Ontic.Harness
  def history(%{"id" => id}) when is_binary(id) do
    case Keyword.get(config(), :histories, %{}) do
      %{^id => messages} ->
        {:ok, messages}

      _ ->
        case Keyword.get(config(), :history, []) do
          reader when is_function(reader, 0) -> {:ok, reader.()}
          messages -> {:ok, messages}
        end
    end
  end

  def history(_pointer), do: {:error, :gone}

  # A subagent's transcript, as the test puts it under `:subagents`: a
  # result or a function giving one, by work id. Any other id is gone. A
  # session with no pointer yet fails as the real readers do.
  @impl Ontic.Harness
  def subagent_history(nil, _work_id, _opts), do: {:error, {:bad_pointer, "no pointer"}}

  def subagent_history(_pointer, work_id, _opts) do
    case Keyword.get(config(), :subagents, %{}) do
      %{^work_id => read} when is_function(read, 0) -> read.()
      %{^work_id => result} -> result
      _ -> {:error, :gone}
    end
  end

  defp config, do: Ontic.Env.get(__MODULE__, [])

  ## Test setup

  @doc """
  Points the runtime at the fake for the calling test and returns
  `%{log: path, shims: dir, registry: dir}`. Options: `:profile_env`, extra
  env entries for every profile in the tmp registry, and `:extra_profiles`,
  additional profile names for tests that change domain mappings.
  """
  def setup(opts \\ []) do
    root = Ontic.TestTmp.dir!("fake-harness")
    shims = Path.join(root, "shims")
    registry = Path.join(root, "registry")
    log = Path.join(root, "fake.log")
    File.mkdir_p!(shims)

    for name <- ~w(claude codex agy grok), do: File.ln_s!(executable(), Path.join(shims, name))

    env = Map.merge(%{"FAKE_HARNESS_LOG" => log}, Map.new(Keyword.get(opts, :profile_env, [])))

    names = ~w(work k3 personal team) ++ Keyword.get(opts, :extra_profiles, [])

    for harness <- ~w(claude codex grok) do
      profiles =
        for name <- names, into: %{} do
          {name,
           %{"config_dir" => Path.join([root, "homes", "#{harness}-#{name}"]), "env" => env}}
        end

      path = Path.join([registry, "#{harness}-profiles", "config.json"])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, Jason.encode!(%{"profiles" => profiles}))
    end

    put_env(Ontic.Runtime.Launch, shim_dir: shims, grok: Path.join(shims, "grok"))
    put_env(Ontic.Runtime.Profiles, root: registry)

    unless Keyword.get(opts, :keep_paths, false) do
      paths = Ontic.Env.fetch!(Ontic.Paths)
      put_env(Ontic.Paths, Keyword.put(paths, :state, Path.join(root, "state")))
    end

    put_env(Ontic.Harness,
      modules: Map.new(~w(claude codex antigravity grok)a, &{&1, __MODULE__})
    )

    put_env(__MODULE__, Keyword.get(opts, :fake, []))

    %{log: log, shims: shims, registry: registry, root: root}
  end

  @doc "Puts a process-scoped `:ontic` config override until the test ends."
  def put_env(key, value) do
    Ontic.TestEnv.put(key, value)
  end

  @doc "Every log entry of `type` (\"start\", \"prompt\", ...), oldest first."
  def entries(log, type) do
    case File.read(log) do
      {:ok, text} ->
        # The fake may be midway through its last line, which has no newline yet. A fake that was
        # killed leaves a piece of a line, which is no entry.
        for line <- text |> String.split("\n") |> Enum.drop(-1),
            {:ok, %{^type => entry} = map} <- [Jason.decode(line)],
            do:
              if(is_map(entry), do: entry, else: %{"value" => entry})
              |> Map.put("session", map["session"])

      {:error, _} ->
        []
    end
  end

  @doc "The starts the fake recorded."
  def starts(log), do: entries(log, "start")

  @doc "The prompts the fake received."
  def prompts(log), do: entries(log, "prompt")
end
