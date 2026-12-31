defmodule OnticWeb.ThreadLive.RemoteNames do
  @moduledoc """
  The projects, agents, threads and sessions that a message or a source of a linked thread names
  (ontic.web.threads.req.entity_links), both ends of it.

  The machine that runs the thread looks them up as its own page does (`OnticWeb.Entities`) and
  sends what each is called and how it stands. A link that serves one domain gets no name of the
  other, and such an id or slug reads there as one that nobody knows. The machine the owner looks
  from opens each on that machine's page here.
  """
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.Remote, as: Fleet
  alias OnticWeb.{DomainFocus, Entities, Markdown}

  @kinds ~w(project agent chat session uuid)a
  @shown ~w(project agent thread session)a
  @harnesses ~w(claude codex antigravity grok)a
  @domains ~w(work personal)a

  ## The machine that runs the thread

  @doc """
  `entries` as JSON with the `"names"` in each message of the agent, as far as `focus` reaches,
  what the asking key serves. `known` keeps what was looked up, so a message that grows word by
  word asks for each name once.
  """
  @spec put([map()], DomainFocus.focus() | :none, map()) :: {[map()], map()}
  def put(entries, focus, known) do
    texts = for %{"type" => "agent", "text" => "" <> text} <- entries, do: text

    if texts == [] or focus == :none do
      {Enum.map(entries, &named(&1, [])), known}
    else
      links = known[:names] || Entities.load()
      links = Entities.resolve(links, Enum.flat_map(texts, &named_keys/1))

      entries =
        for entry <- entries, do: named(entry, json(links, keys(entry["text"], links), focus))

      {entries, Map.put(known, :names, links)}
    end
  end

  defp named(%{"type" => "agent"} = entry, names), do: Map.put(entry, "names", names)
  defp named(entry, _names), do: entry

  defp keys(nil, _links), do: []

  defp keys(text, %{vocab: vocab}) do
    slugs = for slug <- Markdown.slugs(text, vocab), do: {vocab[slug], slug}
    Enum.uniq(named_keys(text) ++ slugs)
  end

  # Pull requests are for the pages of this machine alone so far.
  defp named_keys(text),
    do: for({kind, _} = key when kind in @kinds <- Markdown.entity_keys(text), do: key)

  @doc "What `keys` name, as JSON, as far as `focus` reaches."
  @spec of([Entities.key()], DomainFocus.focus() | :none) :: [map()]
  def of(keys, focus) when keys == [] or focus == :none, do: []
  def of(keys, focus), do: Entities.none() |> Entities.resolve(keys) |> json(keys, focus)

  defp json(links, keys, focus) do
    for {kind, key} when kind in @kinds <- keys,
        %{} = entity <- [Entities.lookup(links, kind, key, focus)] do
      Map.reject(
        %{
          "kind" => kind,
          "key" => key,
          "as" => entity.kind,
          "name" => entity.name,
          "path" => entity.href,
          "id" => entity[:id],
          "domain" => domain(entity[:scope]),
          "mark" => mark_json(entity[:mark]),
          "harness" => entity[:harness],
          "presence" => entity[:presence],
          "ended_at" => entity[:ended_at]
        },
        fn {_field, value} -> value == nil end
      )
    end
  end

  defp domain({domain, _space}), do: domain
  defp domain(domain), do: domain

  defp mark_json(%{shape: shape, hue: hue}), do: %{"shape" => shape, "hue" => hue}
  defp mark_json(:harness), do: "harness"
  defp mark_json(_tile), do: nil

  ## The machine the owner looks from

  @doc """
  The names `instance` sent with each of `rows`, in their order, as `Entities.linked/2` takes
  them: nil from an Ontic that sends none yet.
  """
  @spec read([map()], String.t()) :: [map() | nil]
  def read(rows, instance) do
    for row <- rows do
      with names when is_list(names) <- row["names"] do
        known = for name <- names, entity = entity(name, instance), into: %{}, do: entity
        vocab = for {{kind, slug}, _} <- known, kind in [:project, :agent], do: {slug, kind}
        %{named: true, vocab: Map.new(vocab), known: known}
      else
        _older -> nil
      end
    end
  end

  @doc "The names of several messages as one, or nil when no message came with any."
  @spec merge([map() | nil]) :: map() | nil
  def merge(names) do
    names
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(nil, fn
      one, nil ->
        one

      one, all ->
        %{all | vocab: Map.merge(all.vocab, one.vocab), known: Map.merge(all.known, one.known)}
    end)
  end

  defp entity(%{"key" => "" <> key, "name" => "" <> name, "path" => "" <> path} = json, instance) do
    kind = atom(json["kind"], @kinds)
    as = atom(json["as"], @shown)
    href = href(Markdown.internal(path), instance)

    if kind && as && href do
      {{kind, key},
       %{
         kind: as,
         name: name,
         href: href,
         id: if(is_binary(json["id"]), do: json["id"]),
         scope: atom(json["domain"], @domains),
         mark: Fleet.mark_of(json["mark"]) || :unknown,
         harness: atom(json["harness"], @harnesses),
         presence: atom(json["presence"], Presence.values()),
         ended_at: time(json["ended_at"])
       }}
    end
  end

  defp entity(_unreadable, _instance), do: nil

  defp href({:project, slug}, instance), do: Fleet.project_path(instance, slug)
  defp href({:agent, slug}, instance), do: Fleet.agent_path(instance, slug)
  defp href({:chat, slug}, instance), do: Fleet.thread_path(instance, slug)
  defp href({:session, id}, instance), do: Fleet.session_path(instance, id)
  defp href(_none, _instance), do: nil

  defp atom(word, known), do: Enum.find(known, &(Atom.to_string(&1) == word))

  defp time("" <> text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
