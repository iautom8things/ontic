defmodule Ontic.Updates.Updater do
  @moduledoc """
  This machine's own updater, a program outside of Ontic: `ontic-upgrade` on
  Linux, the deploy controller's `ontic-ship` on a Mac, or the one
  `ONTIC_UPDATER` names. Each takes the word `auto` and then `status --json`,
  `now`, `restart`, `check`, `back`, `approve COMMIT`, `pause [HOURS]`, `resume`
  or `on`. `now` and `back` wait until Ontic is quiet, and `restart` ends that wait.

  The updater starts a switch outside of Ontic, because the switch restarts it.
  So every call here answers at once, and `status/0` says how it goes.
  """
  alias Ontic.Ops.Cmd

  @type build :: %{version: String.t() | nil, commit: String.t()}
  @type waiting :: %{
          why: atom(),
          text: String.t() | nil,
          version: String.t() | nil,
          commit: String.t() | nil,
          files: [String.t()],
          compare: String.t() | nil
        }
  @typedoc """
  The owner's last approval here, kept by `Ontic.Updates.Machine` and no part of
  what the updater says: the build they read, the build that ran then, whether the
  updater began, whether they ended the wait, and whether it asked `again` because
  the release files changed once more.
  """
  @type asked :: %{
          commit: String.t(),
          version: String.t() | nil,
          files: [String.t()],
          from: String.t(),
          at: DateTime.t(),
          begun: boolean(),
          hurry: boolean(),
          again: boolean()
        }
  @type stage :: :ask | :approved | :quiet | :installing | :runs | :stopped
  @type status :: %{
          runs: build(),
          back: build() | nil,
          automatic: :on | :off | :paused,
          paused_until: DateTime.t() | nil,
          work: :checking | :waiting | :installing | nil,
          waiting: waiting() | nil,
          last:
            %{
              ok: boolean(),
              at: DateTime.t(),
              text: String.t() | nil,
              agents: %{worked: non_neg_integer(), going: non_neg_integer()} | nil
            }
            | nil,
          asked: asked() | nil,
          agents: non_neg_integer() | nil
        }
  @type action ::
          :now
          | :restart
          | :check
          | :back
          | :resume
          | :on
          | {:approve, String.t()}
          | {:pause, non_neg_integer()}

  @whys [:approval, :quiet, :ready, :building, :tests_failed, :skipped, :hold, :limit, :other]
  # GitHub counts its questions by the hour, for all machines behind one address.
  @limit "GitHub's hourly limit for this network is used up. It tries again within the hour."
  @commit ~r/\A[0-9a-f]{40}\z/
  # How long, in seconds, a page says what became of an approval.
  @started 60
  @shown 300
  @kept 86_400

  @doc "What a page says while GitHub answers no more questions from this network."
  @spec limit() :: String.t()
  def limit, do: @limit

  @doc "What the updater says, or an error on a machine that has none."
  @spec status() :: {:ok, status()} | {:error, term()}
  def status do
    with {:ok, output} <- call(["status", "--json"]),
         {:ok, json} <- Jason.decode(output),
         do: parse(json)
  end

  @doc "Asks for one action. The updater's own words come back when it refuses."
  @spec run(action()) :: :ok | {:error, term()}
  def run(action) do
    with {:ok, _output} <- action |> words() |> call(), do: :ok
  end

  @doc """
  The action a page or another machine names, or nil for a word nobody offers.
  A pause of 0 hours lasts until the owner resumes updates.
  """
  @spec action(map()) :: action() | nil
  def action(%{"ask" => "approve", "commit" => commit}) when is_binary(commit),
    do: if(commit =~ @commit, do: {:approve, commit})

  def action(%{"ask" => "pause", "hours" => hours}) when hours in 0..8760, do: {:pause, hours}
  def action(%{"ask" => "pause"} = params) when not is_map_key(params, "hours"), do: {:pause, 24}
  def action(%{"ask" => word}), do: one_of(word, [:now, :restart, :check, :back, :resume, :on])
  def action(_params), do: nil

  defp words({:approve, commit}), do: ["approve", commit]
  defp words({:pause, 0}), do: ["pause"]
  defp words({:pause, hours}), do: ["pause", Integer.to_string(hours)]
  defp words(action), do: [Atom.to_string(action)]

  defp call(words) do
    with program when is_binary(program) <- program(),
         {:ok, {{output, _errors}, 0}} <-
           Cmd.run_group(program, ["auto" | words],
             env: env(),
             timeout: to_timeout(second: 20),
             separate_stderr?: true
           ) do
      {:ok, output}
    else
      nil -> {:error, :no_updater}
      {:ok, {{_output, errors}, _code}} -> {:error, errors |> String.trim() |> last_line()}
      {:error, reason} -> {:error, reason}
    end
  end

  defp last_line(text), do: text |> String.split("\n") |> List.last()

  # A checkout's server never finds the updater of the Ontic installed beside it.
  defp program do
    home = Ontic.Paths.home()

    cond do
      named = Ontic.Env.get(:updater) || System.get_env("ONTIC_UPDATER") ->
        named

      System.get_env("RELEASE_ROOT") ->
        Enum.find(
          [
            Path.join(home, ".local/bin/ontic-upgrade"),
            Path.join(home, ".local/lib/ontic-deploy/current/ontic-ship")
          ],
          &File.regular?/1
        )

      true ->
        nil
    end
  end

  # Nothing of Ontic's own environment, such as RELEASE_ROOT, reaches the next build.
  defp env do
    kept = System.get_env() |> Map.take(~w(XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS TMPDIR LANG))

    [
      :clear,
      {"HOME", Ontic.Paths.home()},
      {"PATH", "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
      | Map.to_list(kept)
    ]
  end

  @doc "Reads the updater's object. Another machine sends the same one, so only known values pass."
  @spec parse(term()) :: {:ok, status()} | {:error, :unreadable}
  def parse(%{"runs" => runs} = json) do
    case build(runs) do
      nil ->
        {:error, :unreadable}

      runs ->
        {:ok,
         %{
           runs: runs,
           back: older(build(json["back"]), runs),
           automatic: one_of(json["automatic"], [:on, :off, :paused]) || :off,
           paused_until: time(json["paused_until"]),
           work: one_of(json["work"], [:checking, :waiting, :installing]),
           waiting: waiting(json["waiting"]),
           last: last(json["last"]),
           asked: asked(json["asked"]),
           agents: if(is_integer(json["agents"]) and json["agents"] >= 0, do: json["agents"])
         }}
    end
  end

  def parse(_other), do: {:error, :unreadable}

  @doc """
  The machines that take the same builds as this one, as in "Intel Macs". `architecture` is
  the one Erlang was built for, which is the build's own.
  """
  @spec machines(String.t()) :: String.t()
  def machines(architecture \\ to_string(:erlang.system_info(:system_architecture))) do
    arm? = architecture =~ ~r/\A(aarch64|arm)/

    case {architecture =~ "darwin", arm?} do
      {true, true} -> "Apple silicon Macs"
      {true, false} -> "Intel Macs"
      {false, true} -> "Linux on ARM"
      {false, false} -> "Linux on Intel and AMD"
    end
  end

  @doc "What a person calls a build: its version, or its short commit when it has none."
  @spec name(build()) :: String.t()
  def name(%{version: nil, commit: commit}), do: String.slice(commit, 0, 7)
  def name(%{version: version}), do: version

  @doc """
  Where an update stands, for the page that shows it: `:ask` waits for the owner,
  then `:approved`, `:quiet` (it waits for the agents to pause), `:installing` and
  `:runs`. `:stopped` was approved and did not go in. Nil when there is nothing to say.
  """
  @spec stage(status()) :: stage() | nil
  def stage(%{asked: %{again: false} = asked} = status) do
    cond do
      status.runs.commit != asked.from -> :runs
      status.work == :installing or (asked.hurry and status.work != nil) -> :installing
      match?(%{why: :quiet}, status.waiting) -> :quiet
      status.work != nil or match?(%{why: :approval}, status.waiting) -> :approved
      status.waiting != nil -> :stopped
      true -> nil
    end
  end

  def stage(%{work: :installing}), do: :installing
  def stage(%{waiting: %{why: :approval}}), do: :ask
  def stage(%{waiting: %{why: :quiet}}), do: :quiet
  def stage(_status), do: nil

  @doc """
  The build that failed on this machine and that its updater skips since, with the words for it,
  or nil. One that the owner skipped or went back from did not fail.
  """
  @spec failed(status()) :: %{version: String.t(), why: String.t()} | nil
  def failed(%{last: %{ok: false} = last, waiting: %{why: :skipped, version: "" <> _ = version}}),
    do: %{version: version, why: stays_failed(last)}

  def failed(_status), do: nil

  @doc "What a page says of a build that failed, by the `last` of a status."
  @spec stays_failed(map()) :: String.t()
  def stays_failed(last),
    do: "#{last.text || "The old build runs again."} It waits for a newer build."

  @doc "The version that goes in next or just did, or nil when nobody said."
  @spec next(status()) :: String.t() | nil
  def next(%{waiting: %{version: version}}) when version != nil, do: version

  # What waits for quiet has its version only at the start of the updater's words.
  def next(%{waiting: %{text: text}} = status) when text != nil do
    case Regex.run(~r/\A\d+\.\d+\.\d+/, text) do
      [version] -> version
      nil -> approved_version(status)
    end
  end

  def next(status),
    do: if(stage(status) == :runs, do: status.runs.version, else: approved_version(status))

  defp approved_version(%{asked: %{version: version}}), do: version
  defp approved_version(_status), do: nil

  @doc "The owner's approval of `commit`, while the updater says `before`."
  @spec approval(String.t(), status()) :: asked()
  def approval(commit, %{waiting: waiting, runs: runs}) do
    %{
      commit: commit,
      version: if(waiting.commit == commit, do: waiting.version),
      files: waiting.files,
      from: runs.commit,
      at: DateTime.utc_now(:second),
      begun: false,
      hurry: false,
      again: false
    }
  end

  @doc "What became of the approval `asked`, from what the updater says now. Nil ends it."
  @spec follow(asked() | nil, status(), DateTime.t()) :: asked() | nil
  def follow(nil, _status, _now), do: nil

  def follow(asked, %{waiting: waiting, work: work, last: last} = status, now) do
    age = DateTime.diff(now, asked.at)

    cond do
      match?(%{ok: false}, last) and DateTime.compare(last.at, asked.at) != :lt -> nil
      status.runs.commit != asked.from -> if ran_long?(asked, status, now), do: nil, else: asked
      age > @kept -> nil
      match?(%{why: :approval}, waiting) and asked.again -> asked
      asked.again -> nil
      work != nil -> %{asked | begun: true}
      match?(%{why: :approval}, waiting) and asked.begun -> %{asked | again: true}
      waiting == nil and asked.begun -> nil
      (waiting == nil or match?(%{why: :approval}, waiting)) and age > @started -> nil
      true -> asked
    end
  end

  defp ran_long?(asked, %{waiting: waiting} = status, now) do
    since = Enum.max([asked.at | if(status.last, do: [status.last.at], else: [])], DateTime)
    match?(%{why: :approval}, waiting) or DateTime.diff(now, since) > @shown
  end

  @doc "Reads the owner's last approval, from its file or from another machine."
  @spec asked(term()) :: asked() | nil
  def asked(%{"commit" => commit, "from" => from} = json)
      when is_binary(commit) and is_binary(from) do
    if at = time(json["at"]) do
      %{
        commit: commit,
        version: text(json["version"]),
        files: files(json["files"]),
        from: from,
        at: at,
        begun: json["begun"] == true,
        hurry: json["hurry"] == true,
        again: json["again"] == true
      }
    end
  end

  def asked(_none), do: nil

  defp files(files), do: files |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.take(100)

  defp build(%{"commit" => commit} = build) when is_binary(commit) and commit != "",
    do: %{version: text(build["version"]), commit: commit}

  defp build(_none), do: nil

  # After going back, the release that was left is not one to go back to.
  defp older(%{version: back} = build, %{version: runs})
       when is_binary(back) and is_binary(runs) do
    with {:ok, back} <- Version.parse(back), {:ok, runs} <- Version.parse(runs) do
      if Version.compare(back, runs) == :lt, do: build
    else
      _unknown -> build
    end
  end

  defp older(build, _runs), do: build

  # The updater passes on GitHub's own words, which name no time.
  defp waiting(%{"why" => "other", "text" => text} = json) when is_binary(text) do
    if text =~ ~r/rate limit/i,
      do: waiting(%{"why" => "limit", "text" => @limit}),
      else: waiting(json, :other)
  end

  defp waiting(%{"why" => why} = json), do: waiting(json, one_of(why, @whys) || :other)
  defp waiting(_none), do: nil

  defp waiting(json, why) do
    waiting = %{
      why: why,
      text: text(json["text"]),
      version: text(json["version"]) || version_in(json["text"]),
      commit: if(is_binary(json["commit"]) and json["commit"] =~ @commit, do: json["commit"]),
      files: files(json["files"]),
      compare: github(json["compare"])
    }

    if waiting.why != :approval or waiting.commit, do: waiting
  end

  # The updater names a version of its own only for an approval. For the rest its words begin
  # with it, as in "0.2.51 is ready to install."
  defp version_in(text) when is_binary(text) do
    case Regex.run(~r/\A(\d+\.\d+\.\d+) /, text) do
      [_, version] -> version
      nil -> nil
    end
  end

  defp version_in(_none), do: nil

  # The words of a good switch name ports and addresses of this machine.
  defp last(%{"ok" => ok, "at" => at} = json) when is_boolean(ok) do
    if at = time(at),
      do: %{
        ok: ok,
        at: at,
        text: if(!ok, do: text(json["text"])),
        agents: went_on(json["agents"])
      }
  end

  defp last(_none), do: nil

  # The agents that worked before the switch, and how many of them went on.
  defp went_on(%{"worked" => worked, "going" => going})
       when is_integer(worked) and is_integer(going) and going in 0..worked//1,
       do: %{worked: worked, going: going}

  defp went_on(_none), do: nil

  defp one_of(value, allowed) when is_binary(value),
    do: Enum.find(allowed, &(Atom.to_string(&1) == value))

  defp one_of(_value, _allowed), do: nil

  defp text(value) when is_binary(value) and value != "", do: String.slice(value, 0, 500)
  defp text(_value), do: nil

  defp github("https://github.com/" <> _ = url), do: url
  defp github(_url), do: nil

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_value), do: nil
end
