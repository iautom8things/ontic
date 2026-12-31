defmodule OnticWeb.ThreadLive.RemoteCouncil do
  @moduledoc """
  The councils of a thread on another of the owner's machines
  (ontic.web.threads.req.linked_council), both ends of it.

  The machine that runs the thread sends a council's card as a `council` entry (`with_cards/3`),
  and again when a member's state changes. When the owner opens the council it answers how the
  members stand and what those at work do (`json/3`), and one member's answer (`answer_json/5`).

  The machine the owner looks from turns both back into what `OnticWeb.ThreadComponents` draws
  for a council of its own (`decode/2`, `panes/1`, `answer/3`).

  A link that serves one domain hears of no member of the other one. In a thread of a project that
  the owner opened to it, it hears how the members stand and what they answered, and not what they
  do (`opened_json/1`).
  """
  alias Ontic.Agents.Presence
  alias Ontic.{Domains, Runtime, UUID}
  alias OnticWeb.{DomainFocus, Entities, Markdown, ThreadComponents}
  alias OnticWeb.ThreadLive.{Council, CouncilRoom, Entries, Remote, RemoteFact, Thread}

  @harnesses ~w(claude codex antigravity grok)a
  @outcomes ~w(running answered ended)a
  @presences ~w(waiting stuck working idle off)a
  # The most of one answer, and of what a member writes, that goes over in one read.
  @answer_max 256 * 1024
  @draft_max 16 * 1024
  @cut "\n\n_Cut here. The whole answer is in its own thread._"

  ## The machine that runs the thread

  @doc "`entries` with its card, as JSON, on each council that `thread` asked."
  @spec with_cards([map()], Thread.t(), atom()) :: [map()]
  def with_cards(entries, thread, only) do
    Enum.map(entries, fn
      %{type: :council} = entry -> Map.put(entry, :card, card(thread, entry, only))
      entry -> entry
    end)
  end

  @doc "The cards of the council entries `asked`, as a link that serves `only` reads them."
  @spec cards(Thread.t(), [map()], atom()) :: [map()]
  def cards(thread, asked, only),
    do: for(entry <- asked, card = card(thread, entry, only), do: card)

  @doc "The council entries among the JSON `entries` that can still change, by their council."
  @spec open([map()]) :: %{String.t() => map()}
  def open(entries) do
    for %{"type" => "council", "council" => id, "members" => members} = json <- entries,
        Enum.any?(members, &(&1["outcome"] == "running")),
        into: %{},
        do: {id, json}
  end

  @doc "The council that the call which just ended in the live session `id` asked, or nil."
  @spec start(Entries.t(), map(), String.t()) :: map() | nil
  def start(
        state,
        %{at: at, event: {:tool_updated, %{call_id: call, result: %{status: :completed}}}},
        id
      ) do
    with run when is_binary(run) <- state.calls[call],
         %{calls: calls} <- state.runs[run],
         %{tool: "helpers.council"} <- Enum.find(calls, &(&1.call_id == call)),
         %{output: output} <- Runtime.Session.call_detail(id, call),
         %{council_id: _} = entry <- Entries.council_entry(call, output, at) do
      entry
    else
      _other -> nil
    end
  end

  def start(_state, _stamped, _id), do: nil

  # Whose members are gone, or none of which the link may know, is not named at all.
  defp card(thread, %{council_id: id} = entry, only) do
    case Council.members(thread, id, only) do
      [] ->
        nil

      members ->
        members
        |> council_json(only)
        |> Map.merge(%{"id" => entry.id, "type" => "council", "at" => entry.at})
    end
  end

  @doc """
  The council `id` of `thread` with what each member at work does, or nil when there is none that
  a link for `only` may know.
  """
  @spec json(Thread.t(), String.t(), atom()) :: map() | nil
  def json(thread, id, only) do
    with [_ | _] = members <- members(thread, id, only) do
      panes =
        for %{outcome: :running, presence: presence} = member <- members,
            presence not in [:off, :stuck],
            into: %{},
            do: {member.id, if(member[:away], do: works(), else: pane_json(member.id, only))}

      members |> council_json(only) |> Map.put("panes", panes)
    else
      [] -> nil
    end
  end

  # What an opened thread says of a council, by name. A field that is added later stays here.
  @opened ~w(id type at council topic members)
  @opened_member ~w(id role label harness model effort profile domain outcome presence since why
                    failed)

  @doc """
  A council's card, or `json/3` of it, for a link that the owner opened the thread's project to
  (ontic.access.req.shared_project). Of a member at work it says that it works, and no step. Its
  own thread is a helper's, which such a link does not open.
  """
  @spec opened_json(map()) :: map()
  def opened_json(%{"members" => members} = json) do
    members =
      for member <- members do
        member
        |> Map.take(@opened_member)
        |> Map.update!("presence", &if(&1 == :waiting, do: :working, else: &1))
        |> Map.put("opens", false)
      end

    panes =
      for %{"outcome" => "running", "presence" => :working, "id" => id} <- members,
          into: %{},
          do: {id, works()}

    json |> Map.take(@opened) |> Map.merge(%{"members" => members, "panes" => panes})
  end

  @doc """
  What `member` of the council `id` answered, as an agent's message with the facts and tickets
  that `focus` may read, or nil for no such member.
  """
  @spec answer_json(Thread.t(), String.t(), String.t(), atom(), DomainFocus.focus() | :none) ::
          {:ok, map()} | {:error, String.t()} | nil
  def answer_json(thread, id, member, only, focus) do
    with %{outcome: :answered} = member <-
           thread |> members(id, only) |> Enum.find(&(&1.id == member)) do
      case Council.answer(member) do
        {:ok, nil} ->
          {:ok, %{"answer" => nil}}

        {:ok, text} ->
          entry = %{"id" => member.id, "type" => "agent", "text" => cut(text), "done" => true}
          {[entry], _known} = Remote.with_facts([entry], focus)
          {:ok, %{"answer" => entry}}

        {:error, _reason} ->
          {:error, "The answer could not be read there."}
      end
    else
      _none -> nil
    end
  end

  defp members(thread, id, only) do
    case UUID.cast_text(id) do
      {:ok, id} -> Council.members(thread, id, only)
      _other -> []
    end
  end

  defp cut(text) when byte_size(text) <= @answer_max, do: text
  defp cut(text), do: String.byte_slice(text, 0, @answer_max) <> @cut

  # That it works, and no step.
  defp works, do: %{"text" => Presence.word(:working), "steps" => []}

  defp council_json([first | _] = members, only) do
    %{
      "council" => first.council_id,
      "topic" => first.topic,
      "members" => Enum.map(members, &member_json(&1, only))
    }
  end

  defp member_json(member, only) do
    login? = Domains.shown?(only, {member.harness, member.profile})

    %{
      "id" => member.id,
      "role" => member.role,
      "label" => member.label,
      "harness" => member.harness,
      "model" => member.model,
      "effort" => member.effort,
      "profile" => if(login?, do: member.profile),
      "domain" => if(login?, do: member.domain),
      "outcome" => to_string(member.outcome),
      "presence" => member.presence,
      "since" => member.since,
      "why" => member.why,
      "failed" => member.failure != nil,
      # A member on a third machine has no thread on this one.
      "opens" => !member[:away]
    }
  end

  defp pane_json(id, only) do
    pane = CouncilRoom.replay(%CouncilRoom{}, Runtime.info(id))
    shown = CouncilRoom.shown(%{pane | calls: Enum.filter(pane.calls, &told?(&1, only))})
    draft = shown.draft && String.slice(shown.draft, -@draft_max, @draft_max)
    %{shown | draft: draft || shown.draft}
  end

  # The words of a call that wrote a fact can name one of the other domain.
  defp told?(_call, nil), do: true

  defp told?(call, _only),
    do: call[:detail_refs] in [nil, []] and call[:detail_incomplete?] != true

  ## The machine the owner looks from

  @doc "The council that `instance` sent, as an entry of the page here, or nil when it is unreadable."
  @spec decode(map(), String.t()) :: map() | nil
  def decode(%{"council" => id, "members" => members} = json, instance)
      when is_binary(id) and is_list(members) do
    case for(%{} = member <- members, read = member(member, json, instance), do: read) do
      [] ->
        nil

      members ->
        %{
          id: json["id"] || "council-" <> id,
          type: :council,
          council_id: id,
          at: time(json["at"]),
          topic: hd(members).topic,
          members: members,
          open: nil
        }
    end
  end

  def decode(_unreadable, _instance), do: nil

  defp member(%{"id" => id, "label" => label} = json, council, instance) when is_binary(label) do
    with {:ok, id} <- UUID.cast_text(id),
         outcome when outcome != nil <- atom(json["outcome"], @outcomes) do
      why = text(json["why"])

      %{
        id: id,
        council_id: council["council"],
        topic: text(council["topic"]) || "its question",
        role: text(json["role"]),
        label: label,
        harness: atom(json["harness"], @harnesses),
        model: text(json["model"]),
        effort: text(json["effort"]),
        profile: text(json["profile"]),
        domain: atom(json["domain"], [:work, :personal]),
        outcome: outcome,
        presence: atom(json["presence"], @presences) || :working,
        since: time(json["since"]),
        why: why,
        # Diagnose asks the Operator of this machine, which knows nothing of it.
        failure: if(json["failed"] == true and why != nil, do: %{}),
        linked: instance,
        opens?: json["opens"] != false
      }
    else
      _unreadable -> nil
    end
  end

  defp member(_unreadable, _council, _instance), do: nil

  @doc "What the members at work do, as `OnticWeb.ThreadLive.CouncilRoom.shown/1` says it, by their id."
  @spec panes(map()) :: %{String.t() => map()}
  def panes(%{"panes" => %{} = panes}) do
    for {id, %{"text" => text} = json} <- panes, is_binary(text), into: %{} do
      {id,
       %{
         incomplete?: json["incomplete?"] == true,
         earlier: if(is_integer(json["earlier"]), do: json["earlier"], else: 0),
         steps: json["steps"] |> List.wrap() |> Enum.filter(&is_binary/1),
         draft: text(json["draft"]),
         text: text,
         acting?: json["acting?"] == true,
         waiting?: json["waiting?"] == true
       }}
    end
  end

  def panes(_older), do: %{}

  @doc "The answer that `instance` sent, with its blocks and the facts and tickets it names."
  @spec answer(map(), String.t(), String.t(), String.t()) :: map() | :none
  def answer(%{"answer" => %{} = json}, member, instance, slug) do
    case Remote.decoded([json], instance) do
      [%{text: text, facts: facts, names: names}] when text != "" ->
        opts =
          [id: "council-answer-" <> member, ref_sheet: "thread-reference", evidence: false] ++
            ThreadComponents.entities(Entities.linked(instance, names))

        facts = RemoteFact.open(facts, instance, slug)
        %{text: text, parts: Markdown.parts(text, opts), facts: facts, names: names}

      _unreadable ->
        :none
    end
  end

  def answer(_none, _member, _instance, _slug), do: :none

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
