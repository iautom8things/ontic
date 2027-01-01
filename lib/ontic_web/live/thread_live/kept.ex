defmodule OnticWeb.ThreadLive.Kept do
  @moduledoc """
  The owner's messages that no session can take yet, because Ontic is
  updating or the thread's machine is out of reach
  (ontic.web.threads.req.kept_messages).

  Each message is one job, so it outlives the restart. The job waits until
  Ontic is up, or that machine answers, and then sends the message as the
  composer would have: once, by its message id, and behind the messages kept
  for the same thread before it. The bubble stands in the thread meanwhile and
  can be cancelled, which returns the text.

  A message the thread refuses stays kept with the reason on its bubble, and
  is tried again. Those behind it say that they wait for it, and carry its id as `behind`.
  When its machine closed the thread to this one it is never sent, and the bubble stays with
  its text until they take it back.

  The first message of a thread opened from another one (`Ontic.Threads.Child`) goes the same
  way, with `opens: true`. It waits for nothing but the thread's own worktree.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 20,
    unique: [keys: [:message_id], states: :incomplete, period: :infinity]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Ops.Quiet
  alias Ontic.Runtime.Inbox
  alias Ontic.{Repo, Runtime, Watches}
  alias OnticWeb.ThreadLive.Thread

  @soon 1
  @offline 5
  @refused 30

  # A closed one only holds its text. Oban deletes ended jobs, so it stays a scheduled one.
  @closed 30 * 24 * 60 * 60

  @registry Ontic.Runtime.Registry

  @typedoc "A thread here by its slug, or one on another machine."
  @type place :: String.t() | {instance :: String.t(), slug :: String.t()}

  @doc """
  Keeps the message for `place` and answers the bubble that shows it. `opens: true` says that
  it is the first one of a new thread, which goes out at once. `at` is when it was written,
  for one that was tried first: it goes before those written after it. `closed: words` says why
  it never goes out, and its bubble holds the text until the owner takes it.
  """
  @spec keep(place(), String.t(), String.t(), [map()], keyword()) :: map()
  def keep(place, message_id, text, attachments \\ [], opts \\ []) do
    {instance, slug} = split(place)
    {images, files} = Enum.split_with(attachments, &Ontic.Attachments.image?/1)

    job =
      %{
        "instance" => instance,
        "thread" => slug,
        "message_id" => message_id,
        "text" => text,
        "attachments" => %{"images" => images, "files" => files},
        "starter" => opts[:starter],
        "opens" => opts[:opens] == true,
        "written" => DateTime.to_iso8601(opts[:at] || DateTime.utc_now())
      }
      |> Map.merge(if opts[:closed], do: %{"closed" => opts[:closed]}, else: %{})
      |> new(
        cond do
          opts[:closed] -> [schedule_in: @closed]
          opts[:opens] -> []
          true -> [schedule_in: @soon]
        end
      )
      |> Oban.insert!()

    entry = entry(job, refused_ahead(place))
    broadcast(place, {:said, entry})
    entry
  end

  @doc """
  Says that this process sends a message to another machine's thread at once. The messages kept
  for `place` wait behind it until `answered/1`, or until this process ends.
  """
  @spec on_its_way(place()) :: :ok
  def on_its_way(place) do
    _ = Registry.register(@registry, sending(place), nil)
    :ok
  end

  @doc "Ends `on_its_way/1` for the thread `key` (`Ontic.Fleet.Remote.key/2`)."
  @spec answered(String.t()) :: :ok
  def answered(key), do: Registry.unregister(@registry, Runtime.registry_key({:sending, key}))

  # The registry forgets a page that is gone a moment later than the page ends.
  defp on_its_way?({_, _} = place) do
    Enum.any?(Registry.lookup(@registry, sending(place)), fn {pid, _} -> Process.alive?(pid) end)
  end

  defp on_its_way?(_here), do: false

  defp sending({instance, slug}),
    do: Runtime.registry_key({:sending, Remote.key(instance, slug)})

  @doc "Whether a message for `place` still waits or is on its way, so a later one waits behind it."
  @spec waiting?(place()) :: boolean()
  def waiting?(place), do: on_its_way?(place) or jobs(place) != []

  @doc "Whether the message is kept here or a session has it already."
  @spec known?(String.t()) :: boolean()
  def known?(message_id), do: job(message_id) != nil or taken?(message_id)

  @doc "The bubbles of the messages kept for `place`, oldest first."
  @spec entries(place()) :: [map()]
  def entries(place) do
    # One its session has already shows in the thread from there.
    ahead = refused_ahead(place)
    for job <- kept(place), not taken?(job.args["message_id"]), do: entry(job, ahead)
  end

  @doc "Takes the message back: its text, or `:gone` once it was sent."
  @spec cancel(String.t()) :: {:ok, String.t()} | :gone
  def cancel(message_id) do
    with %Oban.Job{id: id, args: args} <- job(message_id),
         {1, _} <-
           Repo.delete_all(from j in Oban.Job, where: j.id == ^id and j.state != "executing") do
      broadcast(place(args), {:unsaid, message_id})
      tell_later(place(args), id, refused_ahead(place(args)))
      {:ok, args["text"]}
    else
      _sent -> :gone
    end
  end

  @doc "Follows what happens to the messages kept for a thread on another machine."
  @spec subscribe(place()) :: :ok | {:error, term()}
  def subscribe({_, _} = place), do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic(place))

  @doc "Ends `subscribe/1`."
  @spec unsubscribe(place()) :: :ok
  def unsubscribe({_, _} = place), do: Phoenix.PubSub.unsubscribe(Ontic.PubSub, topic(place))

  @doc "The body that takes the first picture of `attachments` to another machine."
  @spec picture([map()]) :: map()
  def picture(attachments) do
    with %{path: path, name: name} <- Enum.find(attachments, &Ontic.Attachments.image?/1),
         {:ok, bytes} <- File.read(path) do
      %{"picture" => %{"name" => name, "png" => Base.encode64(bytes)}}
    else
      _ -> %{}
    end
  end

  @impl Oban.Worker
  def backoff(_job), do: @refused

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"closed" => _words}}), do: {:snooze, @closed}

  def perform(%Oban.Job{args: args} = job) do
    place = place(args)

    if on_its_way?(place) or ahead_of(jobs(place), job.id) != [],
      do: {:snooze, @soon},
      else: send_to(place, args, job)
  end

  defp send_to({instance, slug} = place, args, job) do
    if Remote.down?(Store.get(instance) || %{}) do
      away(place, job)
    else
      with {:ok, files} <- files(instance, slug, attachments(args)),
           body = args |> Map.take(["text", "message_id"]) |> Map.merge(files),
           {:ok, _answer} <- Remote.thread_action(instance, slug, :send, body) do
        sent(place, args, job)
      else
        {:error, reason} when reason in [:offline, :timeout, :updating] -> away(place, job)
        {:error, {:refused, words}} -> refused(place, job, words)
        {:error, {:closed, words}} -> closed(place, job, words)
        {:error, _reason} -> refused(place, job, "#{instance} did not take it.")
      end
    end
  end

  defp send_to(slug, args, job) do
    cond do
      Quiet.draining?() or not Watches.ready?() ->
        {:snooze, @soon}

      taken?(args["message_id"]) ->
        sent(slug, args, job)

      thread = Thread.load(slug) ->
        start_and_send(thread, args, job)

      true ->
        Logger.warning("a kept message lost its thread #{slug}")
        {:cancel, "The thread is gone."}
    end
  end

  defp files(_instance, _slug, []), do: {:ok, %{}}

  # A machine on an older Ontic takes one picture with the message and no files. A message
  # with more than that waits until all of it can go.
  defp files(instance, slug, refs) do
    case Remote.put_files(instance, slug, refs) do
      {:ok, files} ->
        {:ok, %{"attachments" => files}}

      {:error, :updating} ->
        if match?([%{mime: "image/" <> _}], refs),
          do: {:ok, picture(refs)},
          else: {:error, {:refused, "#{instance} needs an update to take what is attached."}}

      error ->
        error
    end
  end

  defp start_and_send(thread, args, job) do
    with {:ok, id} <- Thread.wake(thread),
         entry = %{entry(job) | kept: nil, queued: busy?(id)},
         _ = broadcast(thread.slug, {:said, entry}),
         reply when reply in [:ok, :duplicate] <-
           Runtime.send_message(id, args["message_id"], args["text"], attachments(args),
             starter: args["starter"]
           ) do
      # A page that opened in between still read the message as kept.
      broadcast(thread.slug, {:sent, entry})
      tell_later(thread.slug, job.id, nil)
      :ok
    else
      {:error, reason} ->
        if reason in [:not_live, :live, :worktree_pending] or Runtime.updating?(reason) do
          broadcast(thread.slug, {:said, entry(job)})
          {:snooze, @soon}
        else
          refused(thread.slug, job, why_not(thread, reason))
        end
    end
  end

  defp why_not(%{record: %{worktree_error: "" <> _ = words}}, :worktree_failed),
    do: "Its worktree could not be made: " <> words

  defp why_not(thread, reason), do: Thread.start_refusal(thread, reason)

  defp sent(place, args, job) do
    broadcast(place, {:said, %{entry(args, DateTime.utc_now()) | kept: nil, queued: false}})
    tell_later(place, job.id, nil)
    :ok
  end

  # The bubble says once that the machine did not take it, then waits quietly.
  defp away(_place, %{args: %{"away" => true}}), do: {:snooze, @offline}

  defp away(place, job) do
    note(place, job, "away", true)
    {:snooze, @offline}
  end

  defp refused(place, job, words) do
    note(place, job, "refused", words)
    tell_later(place, job.id, refused_ahead(place))
    {:snooze, @refused}
  end

  # That machine does not let this one write there, so no later try is taken either.
  defp closed(place, job, words) do
    note(place, job, "closed", words)
    tell_later(place, job.id, nil)
    {:snooze, @closed}
  end

  # What became of job `id` changes what those behind it wait for: `ahead`, or nothing.
  defp tell_later(place, id, ahead) do
    for job <- jobs(place), job.id != id, do: broadcast(place, {:said, entry(job, ahead)})
  end

  defp ahead_of(jobs, id), do: Enum.take_while(jobs, &(&1.id != id))

  # The oldest message that waits, once it is refused. It holds up all behind it.
  defp refused_ahead(place) do
    case jobs(place) do
      [%{args: %{"refused" => _words}} = job | _later] -> job
      _none -> nil
    end
  end

  defp note(place, %{id: id, args: args} = job, key, value) do
    args = Map.put(args, key, value)
    Repo.update_all(from(j in Oban.Job, where: j.id == ^id), set: [args: args])
    broadcast(place, {:said, entry(%{job | args: args})})
  end

  defp busy?(id), do: match?(%{status: s} when s in [:running, :waiting], Runtime.info(id))

  defp taken?(message_id),
    do: Repo.exists?(from r in Inbox.Row, where: r.message_id == ^message_id)

  # Few messages wait at a time, so the args are compared here and not in SQL,
  # which would need its own JSON operators for each database.
  defp jobs(place), do: Enum.reject(kept(place), &is_map_key(&1.args, "closed"))

  # With those that are never sent.
  defp kept(place) do
    worker = inspect(__MODULE__)

    from(j in Oban.Job,
      where: j.worker == ^worker,
      where: j.state in ["available", "scheduled", "executing", "retryable"]
    )
    |> Repo.all()
    |> Enum.sort_by(&{written(&1), &1.id})
    |> Enum.filter(&(place == :any or place(&1.args) == place))
  end

  # When it was written, which an older job does not say.
  defp written(%{args: %{"written" => at}}), do: at
  defp written(%{inserted_at: at}), do: DateTime.to_iso8601(at)

  defp job(message_id), do: Enum.find(kept(:any), &(&1.args["message_id"] == message_id))

  defp entry(%Oban.Job{args: args, inserted_at: at}), do: entry(args, at || DateTime.utc_now())

  defp entry(%Oban.Job{} = job, nil), do: entry(job)

  defp entry(%Oban.Job{id: id} = job, %Oban.Job{id: ahead, args: first}) do
    if ahead != id and not is_map_key(job.args, "closed") do
      by = first["instance"] || "this thread"
      words = "Waits for the message before it, which #{by} refused"
      %{entry(job) | kept: words, behind: first["message_id"]}
    else
      entry(job)
    end
  end

  defp entry(args, at) do
    %{
      id: "you-" <> args["message_id"],
      type: :you,
      message_id: args["message_id"],
      text: args["text"],
      at: at,
      written: written_at(args) || at,
      queued: true,
      kept: note(args),
      behind: nil,
      attachments: attachments(args)
    }
  end

  defp written_at(%{"written" => written}) do
    {:ok, at, _offset} = DateTime.from_iso8601(written)
    at
  end

  defp written_at(_older), do: nil

  defp note(%{"closed" => words}), do: "Not sent. " <> words
  defp note(%{"refused" => words}), do: "Not sent yet. " <> words

  defp note(%{"instance" => name} = args) when is_binary(name) do
    if args["away"] || Remote.down?(Store.get(name) || %{}),
      do: "Sends when #{name} is back",
      else: "Sending to #{name}"
  end

  defp note(%{"opens" => true}),
    do: if(Quiet.draining?(), do: "Sends " <> Quiet.resumes(), else: "Starting")

  defp note(_args), do: "Sends " <> Quiet.resumes()

  defp attachments(%{"attachments" => %{"images" => images, "files" => files}}),
    do: Inbox.Row.images(%{"images" => stored(images), "files" => stored(files)})

  # A job that was just inserted still holds the refs with atom keys.
  defp stored(refs), do: refs |> Jason.encode!() |> Jason.decode!()

  defp split({instance, slug}), do: {instance, slug}
  defp split(slug), do: {nil, slug}

  defp place(%{"instance" => name, "thread" => slug}) when is_binary(name), do: {name, slug}
  defp place(%{"thread" => slug}), do: slug

  defp broadcast({_, _} = place, change),
    do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(place), {:kept, place, change})

  defp broadcast(slug, change) do
    with %Thread{} = thread <- Thread.load(slug) do
      topic = Thread.topic(thread)
      Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, change})
    end
  end

  defp topic({instance, slug}),
    do: Ontic.Env.test_topic("thread:kept:" <> Remote.key(instance, slug))
end
