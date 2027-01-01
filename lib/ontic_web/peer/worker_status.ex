defmodule OnticWeb.Peer.WorkerStatus do
  @moduledoc """
  What an agent on a linked machine reads of the workers here (ontic.workers.remote_callers).
  Its route (`OnticWeb.Peer.AgentController`) and its question over an open stream
  (`Ontic.Fleet.Line`) both answer with it, so neither shows more than the other.
  """
  alias Ontic.{Domains, Harness, Workers}

  @type domain :: :work | :personal

  @typedoc """
  Who reads: the `domain` it asks in, the one domain its link serves (`only`, nil for both), and
  whether that link gets all of the projects that the owner opened to it (`whole?`).
  """
  @type reader :: %{domain: domain(), only: domain() | nil, whole?: boolean()}

  @doc """
  Every worker that `reader` sees, or with `ticket_ref`, a ticket or a worker's session, that one,
  or with `limit` so many of the newest.
  """
  @spec answer(map(), reader()) :: map()
  def answer(params, %{only: only} = reader) do
    ref = ref(params["ticket_ref"])
    limit = Ontic.Tools.Schema.integer(params, "limit")
    now = DateTime.utc_now()

    answer =
      if ref || limit,
        do: %{workers: Workers.status(ref, now, [{:limit, limit} | sees(reader)])},
        else: Workers.overview(now, sees(reader))

    workers = answer.workers ++ Workers.opened(ref, only, now, reader.whole?)
    %{answer | workers: Enum.map(workers, &shown(&1, only))}
  end

  @doc """
  The workers a key sees, as `Ontic.Workers.status/3` takes it: a work key those of work, a
  personal key all, and over a link for personal alone the personal ones.
  """
  @spec sees(%{domain: domain(), only: domain() | nil}) :: keyword()
  def sees(%{domain: domain, only: only}),
    do: [work_only: domain == :work, personal_only: only == :personal]

  @doc "One `worker` as a link that serves `only` this domain hears of it, or nil for both."
  @spec shown(map(), domain() | nil) :: map()
  def shown(worker, only), do: worker |> busy() |> without_login(only)

  # A caller reads idle as the end, so a worker that waits for what it started runs.
  defp busy(%{state: "idle", ticket: ref} = worker),
    do: if(Workers.still_working?(ref), do: %{worker | state: "running"}, else: worker)

  defp busy(worker), do: worker

  # A worker of this domain can run on a login of the other one, which a link with one domain
  # does not hear, nor an error that may name it.
  defp without_login(%{profile: profile, harness: label} = worker, only) do
    if Domains.shown?(only, {Harness.labelled(label), profile}),
      do: worker,
      else: worker |> Map.delete(:profile) |> Map.replace(:error, "It did not start there.")
  end

  defp without_login(worker, _only), do: worker

  defp ref(named) when is_binary(named),
    do: if(String.trim(named) != "", do: Workers.ref_of(named) || named)

  defp ref(_none), do: nil
end
