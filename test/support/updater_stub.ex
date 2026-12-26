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
  [ "$1" != status ] || { cat "$dir/status.json"; exit; }
  echo "$*" >>"$dir/asked"
  [ ! -e "$dir/refuses" ] || { cat "$dir/refuses" >&2; exit 1; }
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

    server =
      ExUnit.Callbacks.start_supervised!(
        {Ontic.Updates.Machine, name: nil, background: true, callers: [self()]}
      )

    Ontic.TestEnv.put(:updates_machine, server)
    dir
  end

  @doc "What it says now (`status`), or from the next action `word` on."
  def says!(dir, word, status),
    do: File.write!(Path.join(dir, word <> ".json"), Jason.encode!(Map.merge(base(), status)))

  def refuses!(dir, text), do: File.write!(Path.join(dir, "refuses"), text)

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
