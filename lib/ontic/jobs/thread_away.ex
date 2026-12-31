defmodule Ontic.Jobs.ThreadAway do
  @moduledoc """
  Moves a thread to another machine (ontic.runtime.session.req.thread_away), from the machine
  the owner looks from. It waits for the end of the turn, brings the conversation over and
  links the old thread to the new one.

  With `add` the machine gets the project first (`Ontic.Projects.AddThere`), while the thread goes
  on here, and another job then moves the thread into it. While a repository is cloned there, the
  job looks every few seconds, and stops the clone once the owner took the move back.

  `from` and `to` name the machines, nil for this one. Each step can run twice: a move that
  arrived already answers the thread it made. A move that cannot be done leaves the thread
  where it is, with the reason on its page.
  """
  use Oban.Worker,
    queue: :fleet,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:move], states: [:available, :scheduled, :retryable]]

  alias Ontic.{Projects, Repo, Threads}
  alias Ontic.Fleet.Remote
  alias Ontic.Projects.AddThere
  alias Ontic.Threads.{Away, Place}

  @wait_s 3

  @doc "The id of a new move, which the thread it makes takes over."
  @spec id() :: String.t()
  def id, do: Ecto.UUID.generate(version: 7)

  @spec start(%{
          move: String.t(),
          slug: String.t(),
          from: String.t() | nil,
          to: String.t() | nil,
          project: String.t() | nil,
          add: AddThere.how() | nil
        }) :: {:ok, Oban.Job.t()} | {:error, term()}
  def start(args), do: args |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"add" => %{} = add} = args} = job) do
    %{"move" => move} = args
    to = args["to"] || Ontic.Instances.name()

    with {:ok, %{"waits" => true}} <- waits(args),
         {:ok, slug} <- AddThere.run(add, to, move),
         {:ok, _job} <- args |> Map.merge(%{"add" => nil, "project" => slug}) |> start() do
      :ok
    else
      :cloning -> {:snooze, @wait_s}
      {:ok, %{"waits" => false}} -> taken_back(to, move)
      {:error, reason} -> not_done(args, reason, job)
    end
  end

  def perform(%Oban.Job{args: %{"move" => move} = args} = job) do
    case at_source(args, "pack", %{"move" => move}) do
      {:ok, %{"busy" => true}} -> {:snooze, @wait_s}
      {:ok, %{} = pack} -> bring(args, pack, job)
      # Taken back, or the thread is gone.
      {:error, words} when is_binary(words) -> {:cancel, words}
      {:error, reason} -> {:error, reason}
    end
  end

  # Only a clone takes long enough to ask. An older Ontic that sent none does not know the question.
  defp waits(%{"add" => %{"clone" => %{"clone_url" => _url}}, "move" => move} = args),
    do: at_source(args, "waits", %{"move" => move})

  defp waits(_args), do: {:ok, %{"waits" => true}}

  # When that machine is away the next attempt stops it.
  defp taken_back(to, move) do
    case AddThere.stop(to, move) do
      {:error, reason} when reason in [:offline, :timeout] -> {:error, reason}
      _stopped_or_older -> {:cancel, "This move was taken back."}
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 15)

  defp bring(%{"move" => move} = args, pack, job) do
    tmp = Path.join(System.tmp_dir!(), "ontic-move-" <> move)

    try do
      with {:ok, file} <- file(args, pack, tmp),
           {:ok, slug} <- hand_over(args, pack, file),
           {:ok, _linked} <- at_source(args, "gone", %{"move" => move, "as" => slug}) do
        :ok
      else
        {:error, reason} -> not_done(args, reason, job)
      end
    after
      File.rm(tmp)
    end
  end

  defp not_done(args, words, _job) when is_binary(words), do: stays(args, words)

  # The answer can be lost after the thread or the project was made, so it asks again first.
  defp not_done(args, reason, job) do
    if job.attempt >= job.max_attempts or reason in [:updating, :not_found],
      do: stays(args, words(reason, args["to"] || Ontic.Instances.name())),
      else: {:error, reason}
  end

  defp stays(args, words) do
    case at_source(args, "failed", %{"move" => args["move"], "words" => words}) do
      {:error, reason} when not is_binary(reason) -> {:error, reason}
      _told -> {:cancel, words}
    end
  end

  defp words(:updating, name), do: "#{name} runs an older Ontic. Update it first."
  defp words(_reason, name), do: "#{name} did not answer. Try again once it is back."

  defp file(_args, %{"session" => %{"file" => name}}, _tmp) when not is_binary(name),
    do: {:ok, nil}

  defp file(_args, %{"session" => nil}, _tmp), do: {:ok, nil}

  defp file(%{"from" => nil, "slug" => slug}, _pack, _tmp) do
    with %{} = thread <- Threads.get(slug),
         {:ok, path} <- Away.conversation(Place.last(thread)) do
      {:ok, path}
    else
      _none -> {:error, "Its conversation is not there any more."}
    end
  end

  defp file(%{"from" => from, "slug" => slug}, _pack, tmp) do
    case Remote.get_conversation(from, slug, tmp) do
      :ok -> {:ok, tmp}
      :none -> {:error, "Its conversation is not there any more."}
      error -> plain(error)
    end
  end

  defp hand_over(%{"to" => nil, "move" => move, "project" => slug} = args, pack, file) do
    project = slug && Projects.get_by_slug(slug, as: :owner)

    if slug != nil and project == nil,
      do: {:error, "There is no project #{slug} here any more."},
      else:
        with(
          {:ok, thread} <- Away.arrive(move, pack, project, file, args["from"]),
          do: {:ok, thread.id}
        )
  end

  defp hand_over(%{"to" => to, "move" => move, "project" => slug} = args, pack, file) do
    from = args["from"] || Ontic.Instances.name()
    to |> Remote.hand_over(move, pack, slug, file, from) |> plain()
  end

  # The thread's own machine runs these, here or over the link.
  defp at_source(%{"from" => nil, "slug" => slug}, step, params) do
    case Threads.get(slug) do
      nil -> {:error, "This thread is gone."}
      thread -> step(thread, step, params)
    end
  end

  defp at_source(%{"from" => from, "slug" => slug}, step, params),
    do: from |> Remote.thread_act(slug, "place_" <> step, params) |> plain()

  @doc false
  # Also what the linked machine's act runs (OnticWeb.ThreadLive.PlaceAct).
  def step(thread, "pack", %{"move" => move}), do: Away.pack(thread, move)

  def step(thread, "waits", %{"move" => move}),
    do: {:ok, %{"waits" => match?(%{"move" => ^move, "state" => "waiting"}, thread.away)}}

  # `as`, because over the link `slug` names the thread that moved.
  def step(thread, "gone", %{"move" => move, "as" => slug}) when is_binary(slug),
    do: Repo.transact(fn -> Away.gone(thread, move, slug) end)

  def step(thread, "failed", %{"move" => move, "words" => words}) when is_binary(words),
    do: Away.failed(thread, move, String.slice(words, 0, 500))

  def step(_thread, _step, _params), do: {:error, "This move is not whole."}

  defp plain({:error, {:refused, words}}) when is_binary(words), do: {:error, words}
  defp plain(other), do: other
end
