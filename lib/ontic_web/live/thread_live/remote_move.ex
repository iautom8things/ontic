defmodule OnticWeb.ThreadLive.RemoteMove do
  @moduledoc """
  The Move into project card of a thread on another of the owner's machines
  (ontic.web.threads.req.linked_move), both ends of it.

  The machine that runs the thread sends the card as a `move` entry (`cards/3`) and runs its
  answer (`run/4`). Each time it reads the ask, the thread, the project's domain and the logins
  again, so a page that shows an old card changes nothing. The machine the owner looks from turns
  the entry back into what `OnticWeb.ObjectComponents.move_card/1` draws (`decode/2`).

  A link that serves one domain hears of a project of the other one only that there is an ask.
  """
  alias Ontic.{Domains, Instances, Pending, Runtime, Threads}
  alias Ontic.Pending.Item
  alias Ontic.Threads.Move
  alias Ontic.Threads.Thread, as: Record
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.{Entries, Thread}
  alias OnticWeb.ThreadMove

  @statuses ~w(pending setting_up failed moved stayed replaced closed)a
  # What can still change on the thread's own machine.
  @open ~w(pending setting_up failed)
  @harnesses ~w(claude codex antigravity grok)a
  @acts ~w(accept_move decline_move retry_move)

  @doc "The acts of the card, by the events its buttons send."
  @spec acts() :: [String.t()]
  def acts, do: @acts

  ## The machine that runs the thread

  @doc "`entries` with its card, as JSON, on each ask to move `thread`."
  @spec with_cards([map()], Thread.t(), atom()) :: [map()]
  def with_cards(entries, thread, only) do
    Enum.map(entries, fn
      %{type: :proposal, proposal_id: id} = entry ->
        Map.put(entry, :card, List.first(cards(thread, [id], only)))

      entry ->
        entry
    end)
  end

  @doc "The cards of the asks `ids` to move `thread`, as a link that serves `only` reads them."
  @spec cards(Thread.t() | nil, [String.t()], atom()) :: [map()]
  def cards(thread, ids, only) do
    for id <- ids, item = asked(thread, id), do: card(thread, item, only)
  end

  @doc "The cards among `entries` that can still change, by their ask."
  @spec open([map()]) :: %{String.t() => map()}
  def open(entries) do
    for %{"type" => "move", "item" => id, "status" => status} = json <- entries,
        status in @open,
        into: %{},
        do: {id, json}
  end

  @doc "The ask that the call which just ended in the live session `id` stored, or nil."
  @spec start(Entries.t(), map(), String.t()) :: String.t() | nil
  def start(
        state,
        %{at: at, event: {:tool_updated, %{call_id: call, result: %{status: :completed}}}},
        id
      ) do
    with run when is_binary(run) <- state.calls[call],
         %{calls: calls} <- state.runs[run],
         %{tool: "thread.propose_project"} <- Enum.find(calls, &(&1.call_id == call)),
         %{output: output} <- Runtime.Session.call_detail(id, call),
         %{proposal_id: item} <- Entries.proposal_entry(call, output, at) do
      item
    else
      _other -> nil
    end
  end

  def start(_state, _stamped, _id), do: nil

  @doc """
  Runs an answer of the card on `thread`: `accept_move` with the `pair` of a login the card
  offered, `decline_move` or `retry_move`. Answers the card as it stands then. A move that was
  not made says why in it.
  """
  @spec run(Thread.t(), String.t(), map(), atom()) :: {:ok, map()} | {:error, String.t()}
  def run(thread, name, %{"item" => id} = params, only) when name in @acts do
    with %Item{} = item <- asked(thread, id),
         %{"type" => "move"} = card <- card(thread, item, only) do
      case answer(name, card, item, params["pair"]) do
        {:ok, _done} -> {:ok, %{"move" => again(thread, id, only)}}
        {:error, words} -> {:ok, %{"move" => Map.put(again(thread, id, only), "notice", words)}}
      end
    else
      _none ->
        {:error, "That ask is not here any more, or #{Instances.name()} does not share it."}
    end
  end

  def run(_thread, _name, _params, _only), do: {:error, "Name the ask to answer."}

  defp answer("accept_move", card, item, pair) do
    with {:ok, pick} <- pick(card, pair),
         {:ok, record} <- Move.accept(item, pick) do
      Shell.moved(record)
      {:ok, record}
    end
  end

  defp answer("decline_move", _card, item, _pair), do: Move.decline(item)

  # Only the setup of the move this card made.
  defp answer("retry_move", %{"status" => "failed"}, item, _pair) do
    case item.refs["thread_id"] |> Threads.get() |> Move.retry() do
      {:ok, record} ->
        Shell.moved(record)
        {:ok, record}

      {:error, words} when is_binary(words) ->
        {:error, words}

      {:error, _reason} ->
        {:error, "The setup did not start. Try again."}
    end
  end

  defp answer("retry_move", _card, item, _pair), do: {:ok, item}

  # A login only where the thread's own is off, and only one the card offers now.
  defp pick(%{"refusal" => nil}, nil), do: {:ok, nil}

  defp pick(card, pair) do
    case Enum.find(card["choices"], &("#{&1["harness"]}:#{&1["profile"]}" == pair)) do
      %{"harness" => harness, "profile" => profile} ->
        {:ok, {String.to_existing_atom(harness), profile}}

      nil ->
        {:error, "The logins for this move changed. Look again."}
    end
  end

  defp again(thread, id, only) do
    [card] = thread.slug |> Thread.load() |> cards([id], only)
    card
  end

  # An ask about this thread and no other.
  defp asked(%Thread{record: %Record{id: thread}}, id) do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         %Item{kind: :thread_move, refs: %{"thread_id" => ^thread}} = item <- Pending.get(id) do
      item
    else
      _other -> nil
    end
  end

  defp asked(_thread, _id), do: nil

  defp card(%Thread{record: record} = thread, item, only) do
    base = %{"id" => "proposal-" <> item.id, "at" => item.inserted_at}

    case ThreadMove.view(item.id, record, pairs(thread, only)) do
      %{status: :gone} ->
        words = "This ask to move the thread is gone."
        Map.merge(base, %{"type" => "system", "text" => words, "inner" => true})

      %{project: %{domain: domain}} when only != nil and domain != only ->
        words = "This thread asks to move into a project that #{Instances.name()} does not share."
        Map.merge(base, %{"type" => "system", "text" => words, "inner" => true})

      view ->
        Map.merge(base, json(view, only))
    end
  end

  defp json(view, only) do
    %{
      "type" => "move",
      "item" => view.item_id,
      "status" => to_string(view.status),
      "project" => %{
        "name" => view.project.name,
        "domain" => to_string(view.project.domain)
      },
      "reason" => view.reason,
      "repo" => view.repo,
      "branch" => view.branch,
      "settled_at" => view.settled_at,
      "error" => if(view.status == :failed, do: error(view.error, only)),
      # Read on a linked machine, whose own Settings do not change it.
      "refusal" =>
        if(view.refusal,
          do: String.replace(view.refusal, "in Settings", "on #{Instances.name()} in Settings")
        ),
      "current" => if(view.refusal && shown?(view.current, only), do: login(view.current)),
      "choices" => if(view.refusal, do: Enum.map(view.choices, &login/1), else: [])
    }
  end

  # The words of a setup can hold paths of this machine.
  defp error(nil, _only), do: nil
  defp error(words, nil), do: words
  defp error(words, _only), do: Ontic.Paths.names_only(words)

  # The logins are read only when the thread's own is off.
  defp pairs(%Thread{record: record} = thread, only) do
    if Domains.refusal({record.harness, record.profile}),
      do: thread |> Thread.choices() |> elem(0) |> Enum.filter(&shown?(&1, only)),
      else: []
  end

  defp shown?(%{harness: harness, profile: profile}, only),
    do: Domains.shown?(only, {harness, profile})

  defp login(%{harness: harness, profile: profile, domain: domain}),
    do: %{
      "harness" => to_string(harness),
      "profile" => profile,
      "domain" => to_string(domain)
    }

  ## The machine the owner looks from

  @doc "The card that `instance` sent, as an entry of the page here, or nil when it cannot be read."
  @spec decode(map(), String.t()) :: map() | nil
  def decode(%{"item" => item, "project" => %{"name" => name} = project} = json, instance)
      when is_binary(item) and is_binary(name) do
    if status = atom(json["status"], @statuses) do
      choices = for %{} = login <- List.wrap(json["choices"]), read = read_login(login), do: read

      %{
        id: json["id"],
        type: :proposal,
        proposal_id: item,
        call_id: nil,
        at: time(json["at"]),
        linked: instance,
        item_id: item,
        project: %{name: name, domain: atom(project["domain"], [:work, :personal])},
        reason: text(json["reason"]),
        repo: text(json["repo"]),
        branch: text(json["branch"]),
        status: status,
        settled_at: time(json["settled_at"]) || time(json["at"]),
        notice: text(json["notice"]),
        error: text(json["error"]),
        refusal: text(json["refusal"]),
        current: read_login(json["current"]),
        choices: choices
      }
    end
  end

  def decode(_unreadable, _instance), do: nil

  defp read_login(%{"harness" => harness, "profile" => profile} = json) when is_binary(profile) do
    if harness = atom(harness, @harnesses),
      do: %{
        harness: harness,
        profile: profile,
        domain: atom(json["domain"], [:work, :personal])
      }
  end

  defp read_login(_none), do: nil

  defp atom(word, known), do: Enum.find(known, &(to_string(&1) == word))

  defp text(word) when is_binary(word) and word != "", do: word
  defp text(_none), do: nil

  defp time(word) when is_binary(word) do
    case DateTime.from_iso8601(word) do
      {:ok, at, _offset} -> at
      _other -> nil
    end
  end

  defp time(_none), do: nil
end
