defmodule OnticWeb.MemoryThings do
  @moduledoc """
  The things that facts are about, on /memory: the owner makes two of them one, here or on a linked
  machine, and lists the people of a linked one.

  Each function takes a machine, nil for this one. For a linked machine
  (ontic.web.shell.req.linked_merge) `OnticWeb.Peer.MemoryController` answers with what it does
  here. A thing can hold facts of both domains, so only a link that sees the whole machine has this.
  """
  alias Ontic.Fleet.Store
  alias Ontic.Ontology
  alias Ontic.Ontology.Merging
  alias OnticWeb.{LinkedAsk, MemoryPeople}

  @people "/peer/v1/operator/memory/people"
  @thing "/peer/v1/operator/memory/thing"
  @merge "/peer/v1/operator/memory/merge"

  @typedoc """
  `this` thing, or nil when it is part of another one already, those `found` that can be the same,
  and those merged into it `before`.
  """
  @type thing :: %{
          this: Merging.choice() | nil,
          found: [Merging.choice()],
          before: [%{id: String.t(), name: String.t(), at: DateTime.t()}]
        }

  @typedoc "A merge in words, the `change` that Undo takes back and the id of the one that `stays`."
  @type merged :: %{text: String.t(), change: String.t(), stays: String.t()}

  @doc "Whether the machine `name` lets this one list its people and merge there."
  @spec shown?(String.t()) :: boolean()
  def shown?(name),
    do: get_in(Store.get(name) || %{}, [:snapshot, "capabilities", "memory_things"]) == true

  @doc "Where /memory merges the thing `id` with another one."
  @spec merge_path(String.t(), String.t() | nil) :: String.t()
  def merge_path(id, machine) do
    query =
      for {key, "" <> _ = value} <- [instance: machine, subject: id, merge: "1"], do: {key, value}

    "/memory?" <> URI.encode_query(query)
  end

  @doc "The thing `id` with those whose names have `words`, or that look alike without words."
  @spec thing(String.t() | nil, String.t(), String.t()) :: {:ok, thing()} | {:error, String.t()}
  def thing(nil, id, words) do
    {:ok,
     %{
       this: Merging.choice(id),
       found: Merging.candidates(id, words),
       before: Merging.merged_into(id)
     }}
  end

  def thing(name, id, words) do
    with {:ok, json} <- read(name, @thing, id: id, words: words) do
      {:ok,
       %{
         this: choice(json["this"]),
         found: known(json["found"], &choice/1),
         before: known(json["before"], &before/1)
       }}
    end
  end

  @doc "What it would do to merge `goes` into `stays`."
  @spec preview(String.t() | nil, String.t(), String.t()) ::
          {:ok, Merging.preview()} | {:error, String.t()}
  def preview(nil, stays, goes), do: {:ok, Merging.preview(stays, goes)}

  def preview(name, stays, goes) do
    with {:ok, json} <- read(name, @merge, stays: stays, goes: goes), do: {:ok, seen(json)}
  end

  @doc "Merges `goes` into `stays`, when that still does what the `preview` said."
  @spec merge(String.t() | nil, String.t(), String.t(), Merging.preview()) ::
          {:ok, merged()} | {:error, String.t()}
  def merge(nil, stays, goes, preview) do
    with true <- Merging.preview(stays, goes) == preview,
         {:ok, merge} <- Ontology.merge_nodes(:owner, stays, goes) do
      {:ok,
       %{
         text: "Merged #{merge.loser.name} into #{merge.survivor.name}.",
         change: merge.change_id,
         stays: merge.survivor.id
       }}
    else
      false -> {:error, refused(:changed)}
      {:error, why} -> {:error, refused(why)}
    end
  end

  def merge(name, stays, goes, preview) do
    case post(name, %{ask: "merge", stays: stays, goes: goes, seen: preview}) do
      {:ok, %{"text" => "" <> _ = text, "change" => "" <> _ = change}} ->
        {:ok, %{text: text, change: change, stays: stays}}

      {:ok, _unreadable} ->
        {:error, LinkedAsk.undone(name, :late)}

      refusal ->
        refusal
    end
  end

  @doc "Takes a merge back: `id` is its change, or the thing that was merged away."
  @spec take_back(String.t() | nil, String.t()) :: :ok | {:error, String.t()}
  def take_back(nil, id) do
    case Ontology.unmerge(:owner, id) do
      {:ok, _merge} ->
        :ok

      {:error, _changed_or_gone} ->
        {:error,
         "Some of these facts changed after the merge, so it can no longer be taken back."}
    end
  end

  def take_back(name, id) do
    with {:ok, _done} <- post(name, %{ask: "take_back", id: id}), do: :ok
  end

  defp refused(:both_projects),
    do: "Each one belongs to a project, so they stay apart. Archive one project first."

  defp refused(:decision_changed), do: "Both hold a decision, so they stay apart."

  defp refused(_reason), do: "One of them changed just now. Nothing was merged. Pick again."

  ## The machine that answers

  @doc "One tap of the owner on a linked machine: `merge` with the preview it `seen`, or `take_back`."
  @spec tap(map()) :: {:ok, map()} | {:error, String.t()}
  def tap(%{"ask" => "merge", "stays" => stays, "goes" => goes, "seen" => %{} = preview}) do
    with {:ok, stays} <- id(stays),
         {:ok, goes} <- id(goes),
         do: merge(nil, stays, goes, seen(preview))
  end

  def tap(%{"ask" => "take_back", "id" => id}) do
    with {:ok, id} <- id(id), :ok <- take_back(nil, id), do: {:ok, %{}}
  end

  def tap(_params), do: {:error, "Name two things, and what to do."}

  @doc "An id that another machine sent."
  @spec id(term()) :: {:ok, String.t()} | {:error, String.t()}
  def id(id) do
    with :error <- Ecto.UUID.cast(id), do: {:error, "That is not there any more."}
  end

  @doc "A page of the people here as JSON-ready maps."
  @spec people_answer(map()) :: map()
  def people_answer(params) do
    wanted = %{q: text(params["q"]), domain: text(params["domain"]), project_filter: ""}
    page = MemoryPeople.page(wanted, cursor(params["after"]))
    %{people: page.people, next: if(page.more?, do: next(page.cursor))}
  end

  defp next({name, at}), do: DateTime.to_iso8601(at) <> "|" <> name

  defp cursor(value) do
    with "" <> _ <- value,
         [at, name] <- String.split(value, "|", parts: 2),
         {:ok, at, 0} <- DateTime.from_iso8601(at),
         do: {name, at},
         else: (_first -> nil)
  end

  ## The machine that asks

  @doc "A page of the people of the machine `name`, or why there are none."
  @spec people(String.t(), keyword()) ::
          {:ok, %{people: [MemoryPeople.person()], next: String.t() | nil}} | {:error, String.t()}
  def people(name, params) do
    case LinkedAsk.get(name, @people, Enum.reject(params, &(elem(&1, 1) in [nil, ""]))) do
      {:ok, json} -> {:ok, %{people: known(json["people"], &person/1), next: word(json["next"])}}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, "people")}
    end
  end

  defp read(name, path, params) do
    with {:error, why} <- LinkedAsk.get(name, path, params),
         do: {:error, LinkedAsk.unread(name, why, "things")}
  end

  defp post(name, body) do
    with {:error, why} <- LinkedAsk.post(name, @merge, body),
         do: {:error, LinkedAsk.undone(name, why)}
  end

  # What this Ontic cannot read stays out.
  defp known(rows, read), do: for(row <- List.wrap(rows), row = read.(row), do: row)

  defp choice(%{"id" => "" <> _ = id, "name" => "" <> _ = name} = row) do
    %{
      id: id,
      name: name,
      project: word(row["project"]),
      own?: row["own?"] == true,
      facts: number(row["facts"])
    }
  end

  defp choice(_none), do: nil

  defp before(%{"id" => "" <> _ = id, "name" => "" <> _ = name, "at" => at}) do
    with "" <> _ <- at,
         {:ok, at, _offset} <- DateTime.from_iso8601(at),
         do: %{id: id, name: name, at: at},
         else: (_other -> nil)
  end

  defp before(_other), do: nil

  defp person(%{"id" => "" <> _ = id, "name" => "" <> _ = name, "domain" => domain} = row)
       when domain in ["work", "personal"] do
    %{
      id: id,
      name: name,
      domain: String.to_existing_atom(domain),
      project: word(row["project"]),
      accounts: known(row["accounts"], &word/1),
      fact_count: number(row["fact_count"])
    }
  end

  defp person(_other), do: nil

  defp seen(json) do
    %{
      moves: number(json["moves"]),
      doubles: number(json["doubles"]),
      loops: number(json["loops"]),
      clashes: known(json["clashes"], &word/1)
    }
  end

  defp number(n) when is_integer(n) and n >= 0, do: n
  defp number(_other), do: 0

  defp word("" <> _ = word) when word != "", do: word
  defp word(_none), do: nil

  defp text(value) when is_binary(value), do: String.slice(value, 0, 200)
  defp text(_none), do: ""
end
