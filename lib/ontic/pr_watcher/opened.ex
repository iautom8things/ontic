defmodule Ontic.PrWatcher.Opened do
  @moduledoc """
  Notices the pull request a chat or a helper opened, so its thread gets a PR watch by
  itself (ontic.workers.pr_watch_opened). A worker's own goes through `Ontic.Workers.Track`.

  `Ontic.Runtime.Session` hands it each call that completed, with the raw input and output.
  Claude reports every command a REPL script runs as a call of its own, with its own output,
  so a script needs no reading here, however late its results come.
  """
  require Logger

  alias Ontic.{PrWatcher, ThreadGroups}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Track

  @doc """
  Watches the pull request that `call` of `session` opened, beside the session, so the turn
  never waits for it and never fails with it. Any other call does nothing.
  """
  @spec note(Session.t(), map() | nil) :: :ok
  def note(%Session{kind: kind} = session, %{name: name, input: %{} = input, output: output})
      when kind in [:chat, :helper] do
    opened =
      if Track.shell?(name), do: Track.opened(input["command"] || input["cmd"], output), else: []

    for {slug, number} <- opened do
      Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
        watch(session, slug, number)
      end)
    end

    :ok
  end

  def note(_session, _call), do: :ok

  # A helper ends when it answers, so the thread that asked for it hears the news.
  defp watch(session, slug, number) do
    with {_kind, _ref} = target <- ThreadGroups.target_of(session),
         {:error, reason} <- PrWatcher.watch_opened(target, slug, number) do
      Logger.warning("no PR watch for #{slug}##{number}: #{reason}")
    end
  rescue
    error -> Logger.warning("no PR watch for #{slug}##{number}: #{Exception.message(error)}")
  end
end
