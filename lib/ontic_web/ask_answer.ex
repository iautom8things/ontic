defmodule OnticWeb.AskAnswer do
  @moduledoc """
  Reads the answer to one message as it is written, for `OnticWeb.AskSheet`
  (ontic.web.shell.req.ask_about).

  `open/1` joins the thread's feed before the message goes, so what the agent wrote before is
  known, and `follow/3` tells each change of the answer until the turn ends. The feed of a
  thread here is its session's events, and that of a linked machine is the stream its thread
  page reads (`Ontic.Fleet.Remote.stream_thread/3`). Both say the same entries, as
  `OnticWeb.ThreadLive.Remote` writes them. Everything runs in the calling process, so the feed
  ends with it.
  """

  alias Ontic.Fleet
  alias Ontic.Runtime
  alias OnticWeb.ThreadLive.{Kept, Remote, Thread}

  # A linked machine says its page first. The message does not wait longer than this for it.
  @page_ms 2_000

  @turn [:running, :waiting]

  # How far back a message sent before is looked for in its thread.
  @far 200

  # Words come many times a second, and the window is drawn again for each change it hears of.
  @every_ms 100

  @typedoc """
  The answer so far: its messages, oldest first, what the agent does now, and `:done`,
  `:stopped` when it ended with no word, or `:lost` when the feed broke off.
  """
  @type answer :: %{
          texts: [String.t()],
          state: :queued | :working | :waiting | :done | :stopped | :lost,
          now: String.t() | nil
        }

  @typedoc "A question as `OnticWeb.AskSheet.message/3` begins it, and when it went out."
  @type asked :: %{said: String.t(), about: String.t(), at: integer()}

  @doc "Joins the thread `slug`, here or on a linked machine. Nil when it has no feed."
  @spec open(String.t() | {instance :: String.t(), slug :: String.t()}) :: map() | nil
  def open({instance, slug}) do
    with {:ok, ref, _pid} <- Fleet.Remote.stream_thread(instance, slug),
         do: await_page(feed(%{ref: ref, buffer: ""}), deadline()),
         else: (_offline -> nil)
  end

  def open(slug) do
    with %Thread{} = thread <- Thread.load(slug) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Thread.topic(thread))
      # Awake before the message goes, so no quick answer comes before this listens. One that
      # does not start has its reason from the send.
      id = with({:ok, id} <- Thread.wake(thread), do: id, else: (_refused -> nil))
      %{} |> feed() |> join(id) |> known()
    end
  end

  defp feed(source) do
    Map.merge(
      %{known: MapSet.new(), taken?: false, ran?: false, texts: [], status: nil, live: nil},
      source
    )
  end

  defp deadline, do: System.monotonic_time(:millisecond) + @page_ms

  defp await_page(feed, until) do
    receive do
      {:remote_thread, ref, {:data, data}} when ref == feed.ref ->
        {events, feed} = events(feed, data)

        if List.keymember?(events, "page", 0),
          do: events |> Enum.reduce(feed, &read/2) |> known(),
          else: await_page(feed, until)

      {:remote_thread, ref, {:closed, _why}} when ref == feed.ref ->
        nil
    after
      max(until - System.monotonic_time(:millisecond), 0) -> known(feed)
    end
  end

  # What was written before the message went is no answer to it.
  defp known(feed) do
    ids = for {id, _text} <- feed.texts, into: feed.known, do: id
    %{feed | known: ids, texts: [], taken?: false, ran?: false}
  end

  @doc """
  The answer to a message sent before, read from its thread: `{:ended, answer}`, or
  `{:open, feed}` for `follow/3` while a turn runs, or `{:still, answer}` when no turn runs and
  no answer is there. It wakes nobody.

  A thread stores a message under an id of its program, so a stored one is found by its first
  words: what was `said`, and the line that says what it is `about`, since the same question goes
  to one agent about several things. `at` is the unix time in seconds when it went out.
  """
  @spec again(
          String.t() | {instance :: String.t(), slug :: String.t()},
          String.t(),
          asked()
        ) ::
          {:ended, answer()}
          | {:open, map()}
          | {:still, answer()}
          | {:error, :gone | :offline | :unsent | :kept}
  def again({instance, slug} = place, mid, asked) do
    # What waits here for that machine is not in its thread, in reach or not.
    with false <- Enum.any?(Kept.entries(place), &(&1.message_id == mid)),
         {:ok, ref, _pid} <- Fleet.Remote.stream_thread(instance, slug),
         {page, feed} <- first_page(feed(%{ref: ref, buffer: "", mid: mid}), deadline()) do
      resume(feed, page, asked)
    else
      true -> {:error, :kept}
      _offline -> {:error, :offline}
    end
  end

  def again(slug, mid, asked) do
    with %Thread{} = thread <- Thread.load(slug) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Thread.topic(thread))

      if id = Runtime.lookup(thread.key),
        do: Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))

      {page, entries, id} = Remote.page(thread, limit: @far)
      resume(feed(%{id: id, entries: entries, mid: mid}), page, asked)
    else
      nil -> {:error, :gone}
    end
  end

  defp first_page(feed, until) do
    receive do
      {:remote_thread, ref, {:data, data}} when ref == feed.ref ->
        case events(feed, data) do
          {[{"page", page} | _later], feed} -> {page, feed}
          {_none, feed} -> first_page(feed, until)
        end

      {:remote_thread, ref, {:closed, _why}} when ref == feed.ref ->
        nil
    after
      max(until - System.monotonic_time(:millisecond), 0) -> nil
    end
  end

  # What stands between the message and the end of its turn is the answer.
  defp resume(feed, page, asked) do
    entries = page["entries"]

    at =
      Enum.find_index(entries, &(&1["message_id"] == feed.mid)) ||
        Enum.find_index(entries, &stored?(&1, asked)) || length(entries)

    {before, since} = Enum.split(entries, at)

    feed = %{feed | known: MapSet.new(before, & &1["id"]), live: page["live"]}

    case since do
      [] ->
        {:error, :unsent}

      [%{"kept" => kept} | _after_it] when kept not in [nil, false] ->
        {:error, :kept}

      [message | after_it] ->
        message = Map.put(message, "message_id", feed.mid)

        {own, closed?} = turn(after_it, page)
        feed = Enum.reduce([message | own], feed, &entry/2)
        status = status(page["status"])

        feed = %{feed | status: status, ran?: feed.ran? or (feed.taken? and status in @turn)}

        cond do
          closed? or (feed.texts != [] and status in [:idle, :ended] and page["cut"] != true) ->
            state = if feed.texts == [], do: :stopped, else: :done
            {:ended, %{texts: texts(feed), now: nil, state: state}}

          status in @turn ->
            {:open, feed}

          true ->
            {:still, answer(feed)}
        end
    end
  end

  # The entries of the turn, and whether it is over. Another question can join it. It ends with
  # its reply or its run, but a restart leaves the same behind in the middle of a turn, and then
  # Ontic's own line starts the rest of it.
  defp turn(entries, page) do
    {own, rest} = Enum.split_while(entries, &(&1["type"] != "run" and &1["reply"] != true))
    {last, rest} = Enum.split(rest, 1)
    {between, later} = Enum.split_while(rest, &(&1["type"] != "you" and not continues?(&1)))

    case later do
      [%{"type" => "sent"} | more] ->
        {own_later, closed?} = turn(more, page)
        {own ++ last ++ between ++ own_later, closed?}

      _next ->
        running? = page["cut"] == true or status(page["status"]) in @turn
        {own ++ last, last != [] and not (later == [] and running?)}
    end
  end

  defp continues?(entry),
    do:
      entry["type"] == "sent" and
        String.starts_with?(entry["text"] || "", Ontic.Runtime.Recovery.continue_line())

  # The clocks of two machines differ a little.
  defp stored?(%{"type" => "you", "text" => "" <> _ = text, "at" => at}, asked) do
    first = asked.said <> "\n\nAbout " <> asked.about

    with %DateTime{} = at <- time(at),
         true <- DateTime.to_unix(at) >= asked.at - 5 and String.starts_with?(text, first) do
      # Pull request 41 is not 412.
      String.at(text, String.length(first)) in [nil, "\n", ","]
    else
      _other -> false
    end
  end

  defp stored?(_other, _asked), do: false

  defp time("" <> _ = text) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(text), do: at
  end

  defp time(at), do: at

  @doc "Tells `tell` each change of the answer to the message `mid`, and ends with the turn."
  @spec follow(map() | nil, String.t(), (answer() -> term())) :: :ok
  def follow(nil, _mid, tell), do: over(tell, %{texts: []}, :lost)

  def follow(feed, mid, tell) do
    feed = Map.put(feed, :mid, mid)
    tell.(answer(feed))
    loop(feed, tell, nil)
  end

  defp loop(feed, tell, due) do
    receive do
      message ->
        case hear(message, feed) do
          :lost ->
            over(tell, feed, :lost)

          ^feed ->
            loop(feed, tell, due)

          feed ->
            if over?(feed), do: over(tell, feed, nil), else: loop(feed, tell, due || later())
        end
    after
      wait(due) ->
        tell.(answer(feed))
        loop(feed, tell, nil)
    end
  end

  defp later, do: System.monotonic_time(:millisecond) + @every_ms

  defp wait(nil), do: :infinity
  defp wait(due), do: max(due - System.monotonic_time(:millisecond), 0)

  defp over?(feed), do: feed.taken? and feed.ran? and feed.status in [:idle, :ended]

  defp over(tell, feed, state) do
    texts = texts(feed)
    tell.(%{texts: texts, now: nil, state: state || if(texts == [], do: :stopped, else: :done)})
    :ok
  end

  defp answer(feed) do
    state =
      cond do
        not feed.taken? -> :queued
        feed.status == :waiting or feed.live["waiting"] == true -> :waiting
        true -> :working
      end

    %{texts: texts(feed), state: state, now: feed.live["text"]}
  end

  defp texts(feed), do: for({_id, text} <- Enum.reverse(feed.texts), do: text)

  ## A linked machine's stream

  defp hear({:remote_thread, ref, {:data, data}}, %{ref: ref} = feed) do
    {events, feed} = events(feed, data)
    Enum.reduce(events, feed, &read/2)
  end

  defp hear({:remote_thread, ref, {:closed, _why}}, %{ref: ref}), do: :lost

  ## A session here

  defp hear({:session, id, {:event, stamped}}, %{id: id} = feed) do
    {state, entries} = Remote.step(feed.entries, stamped)

    read({"entries", %{"entries" => entries, "live" => Remote.live(state)}}, %{
      feed
      | entries: state
    })
  end

  defp hear({:session, id, {:status, status}}, %{id: id} = feed),
    do: read({"status", %{"status" => to_string(status), "live" => feed.live}}, feed)

  defp hear({:session, id, {:owner_delivered, mid}}, %{id: id, mid: mid} = feed),
    do: %{feed | taken?: true}

  defp hear({:thread, _topic, {:said, %{message_id: mid} = entry}}, %{mid: mid} = feed),
    do: if(entry.queued, do: feed, else: %{feed | taken?: true})

  defp hear({:thread, _topic, {:session, id}}, %{id: was} = feed) when id != was,
    do: join(feed, id)

  defp hear(_other, feed), do: feed

  defp join(feed, nil), do: Map.merge(feed, %{id: nil, entries: nil})

  defp join(feed, id) do
    if feed[:id], do: Phoenix.PubSub.unsubscribe(Ontic.PubSub, Runtime.topic(feed.id))
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    {state, entries, status, _late?} = Remote.join(id)
    feed = Map.merge(feed, %{id: id, entries: state})

    read(
      {"page",
       %{"entries" => entries, "status" => to_string(status), "live" => Remote.live(state)}},
      feed
    )
  end

  ## What both say

  defp events(feed, data) do
    {events, rest} = Fleet.Remote.parse_events(feed.buffer <> data)
    {events, %{feed | buffer: rest}}
  end

  defp read({name, data}, feed) when name in ["page", "entries", "status"] do
    status = status(data["status"]) || feed.status
    feed = %{feed | status: status, live: data["live"] || feed.live}
    feed = Enum.reduce(List.wrap(data["entries"]), feed, &entry/2)
    %{feed | ran?: feed.ran? or (feed.taken? and status in [:running, :waiting])}
  end

  defp read(_other, feed), do: feed

  defp entry(%{"type" => "you", "message_id" => mid} = entry, %{mid: mid} = feed),
    do: if(entry["queued"] || entry["kept"], do: feed, else: %{feed | taken?: true})

  defp entry(%{"type" => "agent", "id" => id, "text" => "" <> _ = text}, feed) do
    cond do
      id in feed.known ->
        feed

      # Still the turn before, which the message waits behind.
      feed[:mid] && not feed.taken? ->
        %{feed | known: MapSet.put(feed.known, id)}

      List.keymember?(feed.texts, id, 0) ->
        %{feed | texts: List.keyreplace(feed.texts, id, 0, {id, text})}

      true ->
        %{feed | texts: [{id, text} | feed.texts], ran?: true}
    end
  end

  defp entry(_other, feed), do: feed

  defp status(text), do: Enum.find([:running, :waiting, :idle, :ended], &(to_string(&1) == text))
end
