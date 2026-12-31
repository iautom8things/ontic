defmodule OnticWeb.MemoryKinds do
  @moduledoc """
  The kinds and link kinds of /memory, Schema: which stand, which wait for the owner, and what the
  owner does with one. `OnticWeb.MemoryLive` reads this machine's with it.

  For a linked machine (ontic.web.shell.req.linked_kinds) `OnticWeb.Peer.MemoryController` answers
  with `answer/0` and `tap/1`, and `read/1` and `act/2` ask it from the other side. A kind is of
  no domain, and its proposal can come from either, so only a link that sees the whole machine has
  them.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Store
  alias Ontic.{Ontology, Pending, Repo}
  alias Ontic.Ontology.{Fact, Kind, LinkKind, Node}
  alias OnticWeb.LinkedAsk

  @path "/peer/v1/operator/memory/kinds"
  @asks %{
    "approve-kind" => {:approve, Kind},
    "reject-kind" => {:reject, Kind},
    "approve-link-kind" => {:approve, LinkKind},
    "reject-link-kind" => {:reject, LinkKind}
  }
  @kind ~w(key label family status updated_at)a
  @link_kind ~w(key label object cardinality status updated_at)a
  @lists ~w(approved_kinds proposed_kinds declined_kinds approved_links proposed_links declined_links)a
  @counts ~w(node_counts fact_counts)a

  @type schema :: %{
          approved_kinds: [Kind.t()],
          proposed_kinds: [Kind.t()],
          declined_kinds: [Kind.t()],
          approved_links: [LinkKind.t()],
          proposed_links: [LinkKind.t()],
          declined_links: [LinkKind.t()],
          node_counts: %{String.t() => pos_integer()},
          fact_counts: %{String.t() => pos_integer()}
        }

  @typedoc "What was done, in words, and the change that Undo takes back."
  @type done :: %{text: String.t(), change: String.t() | nil}

  @spec none() :: schema()
  def none, do: Map.new(@lists, &{&1, []}) |> Map.merge(Map.new(@counts, &{&1, %{}}))

  @doc "The kinds here. One that was proposed and has no open proposal any more was declined."
  @spec read() :: schema()
  def read do
    {kinds, links, proposals, node_counts, fact_counts} =
      Repo.read_many([
        &Ontology.kinds/0,
        &Ontology.link_kinds/0,
        fn ->
          Repo.all(from i in Pending.Item, where: i.kind == :proposal and i.status == :open)
        end,
        fn ->
          Repo.all(
            from n in Node,
              where: is_nil(n.retired_at),
              group_by: n.kind_key,
              select: {n.kind_key, count(n.id)}
          )
        end,
        fn ->
          Repo.all(
            from f in Fact,
              where: is_nil(f.retired_at) and f.status != :replaced,
              group_by: f.predicate,
              select: {f.predicate, count(f.id)}
          )
        end
      ])

    {approved, proposed, declined} = split(kinds, proposals, "kind_key")
    {approved_links, proposed_links, declined_links} = split(links, proposals, "link_kind_key")

    %{
      approved_kinds: approved,
      proposed_kinds: proposed,
      declined_kinds: declined,
      approved_links: approved_links,
      proposed_links: proposed_links,
      declined_links: declined_links,
      node_counts: Map.new(node_counts),
      fact_counts: Map.new(fact_counts)
    }
  end

  defp split(kinds, proposals, ref) do
    open = for %{refs: %{^ref => key}} <- proposals, into: MapSet.new(), do: key
    {approved, rest} = Enum.split_with(kinds, &(&1.status == :approved))
    {proposed, declined} = Enum.split_with(rest, &(&1.key in open))
    {approved, proposed, declined}
  end

  @doc "Approves or declines a kind or a link kind, as the page's button `ask` says."
  @spec run(String.t(), String.t()) :: {:ok, done()} | {:error, term()}
  def run(ask, key) do
    case @asks[ask] do
      {:approve, schema} -> approve(schema, key)
      {:reject, schema} -> reject(schema, key)
      nil -> {:error, :unknown_ask}
    end
  end

  defp approve(Kind, key) do
    with {:ok, kind} <- Ontology.approve_kind(:owner, key),
         do: {:ok, %{text: "Approved kind #{kind.label}.", change: last_change(kind)}}
  end

  defp approve(LinkKind, key) do
    with {:ok, link} <- Ontology.approve_link_kind(:owner, key),
         do: {:ok, %{text: "Approved link kind #{link.label}.", change: last_change(link)}}
  end

  defp reject(schema, key) do
    case Repo.get_by(schema, key: key, status: :proposed) do
      nil ->
        {:error, :not_waiting}

      kind ->
        {ref, what} =
          if schema == Kind, do: {"kind_key", "kind"}, else: {"link_kind_key", "link kind"}

        for item <- Pending.open_for(:proposal, ref, key),
            do: Pending.settle(:owner, item.id, "Declined #{what} #{kind.label}.")

        {:ok, %{text: "Declined #{kind.label}.", change: nil}}
    end
  end

  defp last_change(%schema{id: id}) do
    Repo.one(
      from r in "change_rows",
        where: r.table_name == ^schema.__schema__(:source) and r.row_id == ^id,
        order_by: [desc: r.at],
        limit: 1,
        select: type(r.change_id, Ecto.UUID)
    )
  end

  ## The machine that answers

  @doc "The kinds here as JSON-ready maps."
  @spec answer() :: map()
  def answer do
    for {list, kinds} <- read(), into: %{} do
      {list,
       case kinds do
         [_ | _] -> Enum.map(kinds, &Map.take(&1, fields(&1)))
         counts_or_none -> counts_or_none
       end}
    end
  end

  defp fields(%Kind{}), do: @kind
  defp fields(%LinkKind{}), do: @link_kind

  @doc """
  One tap of the owner on a linked machine: a button `ask` on the kind `key`, or undo of the
  `change` that one made. `seen` is the version of the kind that the page showed.
  """
  @spec tap(map()) :: {:ok, done()} | {:error, String.t()}
  def tap(%{"ask" => "undo", "of" => of, "key" => key, "change" => change})
      when is_map_key(@asks, of) and is_binary(key) and is_binary(change) do
    {_act, schema} = @asks[of]

    with %{} = kind <- Repo.get_by(schema, key: key),
         ^change <- last_change(kind),
         {:ok, _undone} <- Ontology.undo(:owner, change) do
      {:ok, %{text: "Undone.", change: nil}}
    else
      _changed -> {:error, "Undo did nothing because the item changed after that."}
    end
  end

  def tap(%{"ask" => ask, "key" => key, "seen" => seen})
      when is_map_key(@asks, ask) and is_binary(key) do
    {_act, schema} = @asks[ask]
    kind = Repo.get_by(schema, key: key)

    with %{} <- kind,
         true <- DateTime.to_iso8601(kind.updated_at) == seen,
         {:ok, done} <- run(ask, key) do
      {:ok, done}
    else
      {:error, :not_waiting} -> {:error, "That proposal is no longer waiting."}
      {:error, _why} -> {:error, "That did not work. Try again."}
      _gone_or_changed -> {:error, "That kind changed since. Look at it again."}
    end
  end

  def tap(_params), do: {:error, "Name a kind, and what to do."}

  ## The machine that asks

  @doc "Whether the machine `name` shows its kinds to this one."
  @spec shown?(String.t()) :: boolean()
  def shown?(name),
    do: get_in(Store.get(name) || %{}, [:snapshot, "capabilities", "memory_kinds"]) == true

  @doc "The kinds of the machine `name`, or why there are none."
  @spec read(String.t()) :: {:ok, schema()} | {:error, String.t()}
  def read(name) do
    case LinkedAsk.get(name, @path) do
      {:ok, json} -> {:ok, schema(json)}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, "kinds")}
    end
  end

  defp schema(json) do
    lists =
      for list <- @lists, into: %{} do
        {struct, fields} =
          if String.ends_with?(to_string(list), "links"),
            do: {%LinkKind{}, @link_kind},
            else: {%Kind{}, @kind}

        {list,
         for(
           %{"key" => "" <> _, "label" => "" <> _} = row <- List.wrap(json[to_string(list)]),
           do: LinkedAsk.struct_of(struct, row, fields)
         )}
      end

    counts =
      for list <- @counts, into: %{} do
        rows = with rows when not is_map(rows) <- json[to_string(list)], do: %{}
        {list, Map.filter(rows, fn {_key, n} -> is_integer(n) end)}
      end

    Map.merge(lists, counts)
  end

  @doc "Sends the owner's tap to the machine `name`, once."
  @spec act(String.t(), map()) :: {:ok, done()} | {:error, String.t()}
  def act(name, params) do
    case LinkedAsk.post(name, @path, params) do
      {:ok, %{"text" => "" <> _ = text} = done} ->
        change = with change when not is_binary(change) <- done["change"], do: nil
        {:ok, %{text: text, change: change}}

      {:ok, _unreadable} ->
        {:error, LinkedAsk.undone(name, :late)}

      {:error, why} ->
        {:error, LinkedAsk.undone(name, why)}
    end
  end
end
