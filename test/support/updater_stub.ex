defmodule Ontic.UpdaterStub do
  @moduledoc """
  A stand-in for the machine's updater. It answers `status --json` from a file,
  notes what it was asked, and moves to the next status on an action.
  """
  @commit String.duplicate("a", 40)

  @script """
  #!/bin/bash
  dir=$(dirname "$0")
  shift
  [ "$1" != status ] || [ ! -e "$dir/broken" ] || { echo "jq: Could not open file" >&2; exit 2; }
  [ "$1" != status ] || { cat "$dir/status.json"; exit; }
  echo "$*" >>"$dir/asked"
  [ ! -e "$dir/refuses" ] || { cat "$dir/refuses" >&2; exit 1; }
  [ ! -e "$dir/breaks" ] || touch "$dir/broken"
  [ ! -e "$dir/$1.json" ] || cp "$dir/$1.json" "$dir/status.json"
  """

  @doc "The commit of the build that waits in `approval/0`."
  def commit, do: @commit

  @doc "Installs the stand-in for this test and a server that asks it. Returns its folder."
  def install!(status \\ %{}) do
    dir = Ontic.TestTmp.dir!("updater")
    program = Path.join(dir, "updater")
    File.write!(program, @script)
    File.chmod!(program, 0o755)
    says!(dir, "status", status)
    Ontic.TestEnv.put(:updater, program)
    Ontic.TestEnv.put(:updates_asked_file, Path.join(dir, "asked.json"))
    Ontic.TestEnv.put(:nightlies_file, Path.join(dir, "nightlies.json"))
    Ontic.TestEnv.put(:update_dismissed_file, Path.join(dir, "dismissed"))

    server =
      ExUnit.Callbacks.start_supervised!(
        {Ontic.Updates.Machine, name: nil, background: true, callers: [self()]}
      )

    Ontic.TestEnv.put(:updates_machine, server)
    dir
  end

  @doc "Starts a server that updates all machines (`Ontic.Updates.Everywhere`) for this test."
  def everywhere!(id \\ :everywhere) do
    server =
      ExUnit.Callbacks.start_supervised!(
        {Ontic.Updates.Everywhere, name: nil, background: true, callers: [self()]},
        id: id
      )

    Ontic.TestEnv.put(:updates_everywhere, server)
    server
  end

  @doc "What it says now (`status`), or from the next action `word` on."
  def says!(dir, word, status),
    do: File.write!(Path.join(dir, word <> ".json"), Jason.encode!(Map.merge(base(), status)))

  def refuses!(dir, text), do: File.write!(Path.join(dir, "refuses"), text)

  @doc "From the next action on it takes what it is asked and cannot say how it stands."
  def breaks!(dir), do: File.write!(Path.join(dir, "breaks"), "")
  def mends!(dir), do: Enum.each(~w(breaks broken), &File.rm(Path.join(dir, &1)))

  def asked(dir) do
    case File.read(Path.join(dir, "asked")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      _nothing -> []
    end
  end

  def approval do
    %{
      waiting: %{
        why: "approval",
        text: nil,
        version: "0.2.51",
        commit: @commit,
        files: ["bin/ontic-fetch", "packaging/build.py"],
        compare: "https://github.com/iautom8things/ontic/compare/b...a"
      }
    }
  end

  @doc "What it says while an approved build waits for the agents to pause."
  def quiet do
    %{
      work: "waiting",
      waiting: %{why: "quiet", text: "0.2.52 waits until Ontic is quiet: 2 sessions still busy."}
    }
  end

  @doc "What it says once the build of `commit/0` runs, `seconds` after now."
  def installed(seconds \\ 0) do
    at = DateTime.utc_now(:second) |> DateTime.add(seconds) |> DateTime.to_iso8601()

    %{
      runs: %{version: "0.2.52", commit: @commit},
      last: %{ok: true, at: at, text: "Ontic runs 0.2.52."}
    }
  end

  def failure do
    %{
      last: %{
        ok: false,
        at: "2026-12-20T09:14:00Z",
        text: "0.2.51 did not answer, so 0.2.50 runs again."
      }
    }
  end

  defp base do
    %{
      runs: %{version: "0.2.50", commit: String.duplicate("b", 40)},
      back: %{version: "0.2.49", commit: String.duplicate("c", 40)},
      automatic: "on",
      paused_until: nil,
      work: nil,
      waiting: nil,
      last: %{ok: true, at: "2026-12-20T09:12:00Z", text: "Ontic runs 0.2.50 on port 4858."}
    }
  end
end
