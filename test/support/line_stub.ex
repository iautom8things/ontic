defmodule Ontic.LineStub do
  @moduledoc """
  Linked machines that only connect to this one (`Ontic.Fleet.Line`). `links!/1` writes their
  entries, and `answers!/2` opens the stream of one that answers questions as a test says. The
  test gets `{:asked, machine, kind, domain, params}` for each.
  """
  import ExUnit.Callbacks, only: [start_supervised!: 2, stop_supervised: 1]
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.Fleet.Line
  alias Ontic.Instances

  @entry %{"they_connect" => true, "enabled" => false, "allowed_domains" => ["work"]}

  @doc "Links the machines `names`, for work alone."
  def links!(names) do
    # In a folder of its own, since other tests write the shared file at the same time.
    config = Ontic.TestTmp.dir!("links")
    paths = Ontic.Env.fetch!(Ontic.Paths)
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(paths, :config, config))
    entries = for name <- names, do: Map.put(@entry, "name", name)
    File.write!(Instances.peers_path(), Jason.encode!(entries))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  @doc "The machine `name` answers with `answer` of the kind and the parameters, or `:nothing`."
  def answers!(name, answer) do
    away!(name)
    test = self()

    task = fn ->
      Ontic.Env.adopt_callers([test])
      :ok = Line.open(name, Line.kinds())
      loop(name, test, answer)
    end

    start_supervised!(Supervisor.child_spec({Task, task}, id: {:line, name}), [])
    true = eventually(fn -> Line.open?(name) end)
    :ok
  end

  @doc "The machine `name` sleeps: its stream is gone."
  def away!(name) do
    _ = stop_supervised({:line, name})
    true = eventually(fn -> not Line.open?(name) end)
    :ok
  end

  defp loop(name, test, answer) do
    receive do
      {:line_question, text} ->
        %{"id" => id, "kind" => kind, "params" => params, "domain" => domain} =
          Jason.decode!(text)

        send(test, {:asked, name, kind, domain, params})

        case answer.(kind, params) do
          :nothing -> :ok
          {:error, why} -> Line.take(name, id, 422, %{"error" => why})
          answer -> Line.take(name, id, 200, answer |> Jason.encode!() |> Jason.decode!())
        end

        loop(name, test, answer)
    end
  end
end
