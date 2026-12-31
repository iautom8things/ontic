defmodule OnticWeb.SessionLive.Linked do
  @moduledoc """
  The turns of a session on another of the owner's machines
  (ontic.web.shell.req.linked_session): `json/3` on the machine that holds
  the session, `turns/2` on the one that shows it. Messages travel as a
  linked thread's do (`OnticWeb.ThreadLive.Remote.entry_json/1`), so a run
  of tool calls arrives as its label alone and cites carry their chips.
  """
  use OnticWeb, :verified_routes

  alias OnticWeb.Markdown
  alias OnticWeb.ThreadLive.Remote, as: RemoteThread
  alias OnticWeb.ThreadLive.{RemoteDiff, RemoteFact, Thread}

  @by %{"owner" => :owner, "agent" => :agent, "peer" => :peer, "system" => :system}

  @doc """
  A page of `OnticWeb.SessionLive.page/3` for the other machine: the turns, and the turns
  that the pages beside it start from. `rows` are the turns on record by
  number; `focus` is what the asking key serves, and `known` what
  `OnticWeb.ThreadLive.Remote.with_facts/3` starts from.
  """
  @spec json(map(), map(), atom(), map()) :: map()
  def json(page, rows, focus, known \\ %{}) do
    %{
      "said" => "ok",
      "turns" => Enum.map(page.turns, &turn_json(&1, rows[&1.seq], focus, known)),
      "before" => if(page.first > page.source.first, do: page.first),
      "next" => if(page.last < page.source.last, do: page.last)
    }
  end

  @doc "Who ran the session and the thread it belongs to."
  @spec who_json(map()) :: map()
  def who_json(%{name: name, mark: mark, path: path}),
    do: %{"name" => name, "mark" => mark_json(mark), "thread" => slug(path)}

  @doc "The thread that a helper answers."
  @spec asker_json(map() | nil) :: map() | nil
  def asker_json(%{name: name, path: path}), do: %{"name" => name, "thread" => slug(path)}
  def asker_json(nil), do: nil

  @doc """
  How the session goes on, as its page here has it: whether it takes a message, or the line that
  says why not, and the thread of the nearest way on. A helper that cannot resume leads to the
  thread it answers, so `go?` says whether the link may see that one.
  """
  @spec way_json(map(), boolean()) :: map()
  def way_json(%{send: send, line: line, go: go}, go?) do
    go =
      with {kind, path} when go? or send != nil <- go,
           slug when slug != nil <- slug(path),
           do: %{"kind" => kind, "thread" => slug},
           else: (_none -> nil)

    %{"send" => send, "line" => line, "go" => go}
  end

  @doc "What `way_json/2` said, as `OnticWeb.SessionLive` keeps it, or nil from an older Ontic."
  @spec way(map(), String.t()) :: map() | nil
  def way(%{"way" => %{} = json}, instance) do
    go =
      with %{"kind" => kind, "thread" => slug} <- json["go"],
           path when path != nil <- thread_path(instance, slug),
           do: {if(kind == "new_chat", do: :new_chat, else: :thread), path},
           else: (_none -> nil)

    send = Enum.find([:live, :resume], &(to_string(&1) == json["send"]))
    %{send: send, line: if(is_binary(json["line"]), do: json["line"]), go: go}
  end

  def way(_older, _instance), do: nil

  @doc "The slug of the thread at `path` here, or nil for none."
  @spec slug(String.t() | nil) :: String.t() | nil
  def slug("/chat/" <> slug), do: if(Thread.load(slug), do: slug)
  def slug(_none), do: nil

  defp turn_json(turn, row, focus, known) do
    {entries, _known} =
      turn.entries
      |> Enum.flat_map(&RemoteThread.entry_json/1)
      |> RemoteThread.with_facts(focus, known)

    (row || %{"seq" => turn.seq, "started_at" => nil})
    |> Map.merge(%{
      "by" => turn.by,
      "prompt" => prompt_json(turn),
      "from" => from_json(turn.from, focus),
      "command" => turn.command?,
      "replied" => turn.replied?,
      "reply_at" => turn.reply_at,
      "entries" => RemoteDiff.without_paths(entries)
    })
  end

  defp prompt_json(%{prompt: nil}), do: nil

  defp prompt_json(%{prompt: prompt, body: body, seq: seq}) do
    [json] =
      RemoteThread.entry_json(%{
        id: "prompt-#{seq}",
        type: :you,
        text: body,
        at: prompt[:at],
        attachments: prompt[:attachments]
      })

    json
  end

  defp from_json(nil, _focus), do: nil

  # Ontic and the thread a helper answers have neither, and belong to this session.
  defp from_json(from, focus) do
    sender = %{
      "name" => from.name,
      "session_id" => from[:session_id],
      "instance" => from[:instance]
    }

    shown =
      if sender["session_id"] || sender["instance"],
        do: RemoteThread.sender_for(sender, focus),
        else: sender

    %{
      "name" => shown["name"],
      "mark" => if(shown == sender, do: mark_json(from.mark)),
      "instance" => from[:instance],
      "helper" => slug(from[:helper_path])
    }
  end

  defp mark_json(%{shape: shape, hue: hue}), do: %{"shape" => shape, "hue" => hue}
  defp mark_json(mark) when mark in [:system, :remote], do: to_string(mark)
  defp mark_json(_unknown), do: nil

  @doc "The turns in a page `instance` sent, as `OnticWeb.SessionComponents.turn/1` draws them."
  @spec turns(map(), String.t()) :: [map()]
  def turns(page, instance) do
    of = %{instance: instance, slug: page["thread"]}

    for %{"seq" => seq} = turn when is_integer(seq) <- List.wrap(page["turns"]),
        do: turn(turn, of)
  end

  defp turn(%{"entries" => entries} = json, %{instance: instance} = of) when is_list(entries) do
    prompt = List.first(RemoteThread.decoded(List.wrap(json["prompt"]), instance))

    %{
      seq: json["seq"],
      said?: true,
      by: @by[json["by"]],
      from: from(json["from"], instance),
      prompt: prompt && %{at: json["prompt"]["at"], attachments: prompt.attachments},
      body: (prompt && prompt.text) || "",
      context: nil,
      command?: json["command"] == true,
      replied?: json["replied"] == true,
      reply_at: json["reply_at"],
      entries:
        for(
          entry <- RemoteThread.decoded(entries, instance),
          drawn?(entry, of),
          do:
            entry
            |> Map.update!(:facts, &elsewhere(&1, of))
            |> place(of)
        )
    }
  end

  defp turn(json, _of),
    do: %{seq: json["seq"], said?: false, by: json["by"], started_at: json["started_at"]}

  # This page has no drawer, so a fact opens beside its thread and a ticket on its page.
  defp elsewhere(facts, %{instance: instance, slug: slug}) do
    for {name, fact} <- RemoteFact.open(facts, instance, slug), into: %{} do
      ticket_page({name, Map.replace(fact, :patch, false)})
    end
  end

  defp ticket_page({{:ticket, key} = name, ticket}) do
    id = Markdown.ticket_id(key)
    {name, Map.put(ticket, :href, ~p"/tickets/#{ticket.board}/#{id}")}
  end

  defp ticket_page(fact), do: fact

  # A chart, a widget and a file are read through the session's thread.
  defp drawn?(%{type: type}, %{slug: nil}), do: type not in [:part, :files]
  defp drawn?(_entry, _of), do: true

  # What `OnticWeb.SessionLive.Shown` reads once its place comes near. A picture reads itself
  # by its address.
  defp place(%{type: type} = entry, of) when type in [:part, :files],
    do: Map.merge(entry, %{of: of, head?: false})

  defp place(entry, _of), do: entry

  defp from(%{"name" => name} = json, instance) when is_binary(name) do
    %{
      name: name,
      mark: mark(json["mark"]),
      instance: json["instance"],
      helper_path: thread_path(instance, json["helper"])
    }
  end

  defp from(_none, _instance), do: nil

  @doc "The mark a machine sent, or the unknown tile."
  @spec mark(term()) :: map() | atom()
  def mark("system"), do: :system
  def mark("remote"), do: :remote
  def mark(mark), do: Ontic.Fleet.Remote.mark_of(mark) || :unknown

  @doc "Where the thread `slug` on `instance` opens here, or nil."
  @spec thread_path(String.t(), term()) :: String.t() | nil
  def thread_path(instance, slug) when is_binary(slug) and slug != "",
    do: Ontic.Fleet.Remote.thread_path(instance, slug)

  def thread_path(_instance, _none), do: nil
end
