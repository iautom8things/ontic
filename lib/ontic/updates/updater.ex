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
  @type status :: %{
          runs: build(),
          back: build() | nil,
          automatic: :on | :off | :paused,
          paused_until: DateTime.t() | nil,
          work: :checking | :waiting | :installing | nil,
          waiting: waiting() | nil,
          last: %{ok: boolean(), at: DateTime.t(), text: String.t() | nil} | nil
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

  @whys [:approval, :quiet, :ready, :building, :tests_failed, :skipped, :hold, :other]
  @commit ~r/\A[0-9a-f]{40}\z/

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
           last: last(json["last"])
         }}
    end
  end

  def parse(_other), do: {:error, :unreadable}

  @doc "What a person calls a build: its version, or its short commit when it has none."
  @spec name(build()) :: String.t()
  def name(%{version: nil, commit: commit}), do: String.slice(commit, 0, 7)
  def name(%{version: version}), do: version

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

  defp waiting(%{"why" => why} = json) do
    waiting = %{
      why: one_of(why, @whys) || :other,
      text: text(json["text"]),
      version: text(json["version"]),
      commit: if(is_binary(json["commit"]) and json["commit"] =~ @commit, do: json["commit"]),
      files: json["files"] |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.take(100),
      compare: github(json["compare"])
    }

    if waiting.why != :approval or waiting.commit, do: waiting
  end

  defp waiting(_none), do: nil

  # The words of a good switch name ports and addresses of this machine.
  defp last(%{"ok" => ok, "at" => at} = json) when is_boolean(ok) do
    if at = time(at), do: %{ok: ok, at: at, text: if(!ok, do: text(json["text"]))}
  end

  defp last(_none), do: nil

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
