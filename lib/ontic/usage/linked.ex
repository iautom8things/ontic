defmodule Ontic.Usage.Linked do
  @moduledoc """
  The use of linked machines in this machine's own tables (ontic.usage.linked), so that a sum
  reads one place and still has a machine that is away or gone.

  `run/1` takes from one machine what changed there since the last run
  (`Ontic.Usage.ForLink`). `Ontic.Fleet.Copies.Runner` says when. A row has the id it has there
  and the other install's own id as `machine`, which stays when its name changes. So a row that
  comes twice is one row, and one from a link never takes the place of an own row or of another
  machine's. `usage_machines` keeps how far each machine was read and under which domains.

  When a link loses a domain, what came of that domain goes. When the link ends or the machine is
  gone, all of it stays.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [one_of: 2]

  alias Ecto.Changeset
  alias Ontic.Fleet.{Answer, Peer, Protocol, Store}
  alias Ontic.{Instances, Repo}
  alias Ontic.Usage.{Entry, LinkedMachine, LinkedSession, LinkedWork}

  # A row can be saved a moment after one with a later time, so each run reads a little again.
  @again_s 10 * 60
  @path "/peer/v1/operator/usage/entries"
  @sessions ~w(id domain kind project_slug project_name repo_key ticket_ref parent_session_id)a
  @links ~w(id session_id repo_slug pr_number event title at)a
  @counts ~w(turns input output cache_read cache_write cache_write_5m cache_write_1h thinking)a
  @entries ~w(id bucket_at harness source_session_id profile domain account_key model tier band
              assumed filled reported_usd updated_at)a ++ @counts

  @doc "Takes what is new on the machine `name`. Answers how many entries it read."
  @spec run(String.t()) :: {:ok, non_neg_integer()} | {:error, :skipped | String.t()}
  def run(name) do
    # Also one that only connects to this machine: it answers reads over the stream it holds open.
    with %{status: :online, enabled: true, allowed_domains: [_ | _] = allowed} = peer <-
           Store.get(name),
         true <- Protocol.knows?(peer, :usage_entries),
         {:ok, first} <- ask(name, nil),
         {:ok, machine, domains} <- machine(first, allowed) do
      known = Repo.get(LinkedMachine, machine)
      at(name, machine, domains, known)
    else
      {:error, why} -> {:error, why}
      :unreadable -> unreadable(name)
      _off_or_older -> {:error, :skipped}
    end
  end

  @doc "How far the use of the machine `name` is here: its last entry and its last link."
  @spec read_to(String.t()) :: %{at: DateTime.t() | nil, link: Ecto.UUID.t() | nil} | nil
  def read_to(name) do
    Repo.one(
      from m in LinkedMachine,
        where: m.name == ^name,
        order_by: [desc: m.updated_at],
        limit: 1,
        select: %{at: m.entries_at, link: m.links_id}
    )
  end

  defp at(name, machine, domains, known) do
    was = if known, do: known.domains, else: []
    forget(machine, was -- domains)
    # What a new domain brings can be older than the mark.
    mark = if known && domains -- was == [], do: back(known), else: %{}
    known = save!(known, machine, name, domains, mark)
    if domains == [], do: {:ok, 0}, else: take(name, known, mark, 0)
  end

  defp take(name, %{id: machine, domains: domains} = known, mark, count) do
    with {:ok, page} <- ask(name, mark),
         {:ok, ^machine, ^domains} <- machine(page, domains),
         %{"entries" => entries, "links" => links, "sessions" => sessions, "mark" => %{} = next} <-
           page,
         true <- is_list(entries) and is_list(links) and is_list(sessions) do
      {:ok, :ok} = Repo.transaction(fn -> keep(machine, domains, entries, links, sessions) end)
      known = save!(known, machine, name, domains, next)
      count = count + length(entries)

      if page["more"] == true and next != mark,
        do: take(name, known, next, count),
        else: {:ok, count}
    else
      {:error, why} -> {:error, why}
      # The link changed meanwhile. The next run sees how.
      {:ok, _machine, _domains} -> {:error, "The link to #{name} changed."}
      _unreadable -> unreadable(name)
    end
  end

  # An install that was copied with its database has this one's id, and its rows are here.
  defp machine(%{"machine" => id, "domains" => domains}, allowed) when is_list(domains) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        if id == Instances.local!().id,
          do: {:error, :skipped},
          else: {:ok, id, Enum.filter(allowed, &(to_string(&1) in domains))}

      :error ->
        :unreadable
    end
  end

  defp machine(_page, _allowed), do: :unreadable

  ## What is kept

  defp keep(machine, domains, entries, links, sessions) do
    sessions =
      for s <- rows(%LinkedSession{}, sessions, @sessions), fits?(s.domain, domains), do: s

    ids = MapSet.new(sessions, & &1.id)

    entries =
      for e <- entries(entries, ids),
          e.linked_session_id || fits?(e.domain, domains),
          Enum.all?(@counts, &(Map.fetch!(e, &1) >= 0)),
          do: e

    links = for l <- rows(%LinkedWork{}, links, @links), l.session_id in ids, do: l

    store!(LinkedSession, machine, sessions, @sessions)
    store!(Entry, machine, entries, [:linked_session_id | @entries])
    store!(LinkedWork, machine, links, @links)
  end

  # A link for both domains also brings what is of none alone.
  defp fits?(nil, domains), do: match?([_, _], domains)
  defp fits?(domain, domains), do: Enum.any?(domains, &(to_string(&1) == domain))

  defp entries(rows, ids) do
    for %{"session_id" => id} = row <- rows,
        id == nil or id in ids,
        entry <- rows(%Entry{}, [row], @entries),
        do: %{entry | linked_session_id: id}
  end

  # What cannot be read as the table's own types is left out.
  defp rows(struct, rows, fields) do
    for %{"id" => "" <> _} = row <- rows,
        row = Map.reject(row, fn {_key, value} -> is_nil(value) end),
        %{valid?: true} = change <- [Changeset.cast(struct, row, fields)],
        do: Changeset.apply_changes(change)
  end

  defp store!(_schema, _machine, [], _fields), do: :ok

  defp store!(schema, machine, rows, fields) do
    ids = Enum.map(rows, & &1.id)

    own =
      from r in schema,
        where: one_of(r.id, ^ids),
        where: is_nil(r.machine) or r.machine != ^machine

    others = MapSet.new(Repo.all(select(own, [r], r.id)))
    now = DateTime.utc_now()
    times = Map.take(%{inserted_at: now, updated_at: now}, schema.__schema__(:fields))

    rows =
      for row <- rows, row.id not in others do
        times |> Map.merge(Map.take(row, fields)) |> Map.put(:machine, machine)
      end

    Repo.insert_all(schema, Enum.uniq_by(rows, & &1.id),
      conflict_target: :id,
      on_conflict: {:replace, Enum.uniq(fields ++ Map.keys(times)) -- [:id, :inserted_at]}
    )

    :ok
  end

  defp forget(_machine, []), do: :ok

  defp forget(machine, lost) do
    lost = Enum.map(lost, &to_string/1)

    gone =
      from s in LinkedSession,
        where: s.machine == ^machine and (is_nil(s.domain) or s.domain in ^lost)

    ids = select(gone, [s], s.id)

    {:ok, _} =
      Repo.transaction(fn ->
        Repo.delete_all(
          from l in LinkedWork, where: l.machine == ^machine and l.session_id in subquery(ids)
        )

        Repo.delete_all(
          from e in Entry, where: e.machine == ^machine and e.linked_session_id in subquery(ids)
        )

        Repo.delete_all(
          from e in Entry,
            where: e.machine == ^machine and is_nil(e.linked_session_id),
            where: is_nil(e.domain) or e.domain in ^lost
        )

        Repo.delete_all(gone)
      end)

    :ok
  end

  ## How far it was read

  defp save!(known, id, name, domains, mark) do
    (known || %LinkedMachine{id: id})
    |> Changeset.cast(%{entries_at: mark["at"], links_id: mark["link"]}, [:entries_at, :links_id])
    |> Changeset.change(name: name, domains: domains)
    |> Repo.insert_or_update!()
  end

  defp back(known) do
    %{
      "at" => known.entries_at && DateTime.to_iso8601(DateTime.add(known.entries_at, -@again_s)),
      "link" => known.links_id && earlier(known.links_id)
    }
  end

  # An id of version 7 begins with its time in milliseconds, as 12 hex digits.
  defp earlier(<<a::binary-size(8), "-", b::binary-size(4), _rest::binary>>) do
    ms = max(String.to_integer(a <> b, 16) - @again_s * 1000, 0)
    digits = ms |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(12, "0")
    {a, b} = String.split_at(digits, 8)
    "#{a}-#{b}-0000-0000-000000000000"
  end

  ## The link

  defp ask(name, mark) do
    with {:ok, req} <- Peer.stream(name),
         {:ok, %Req.Response{status: 200, body: body}} <-
           Req.get(req, url: @path, params: params(mark)),
         {:ok, %{} = answer} <- Jason.decode(body) do
      {:ok, answer}
    else
      {:error, :offline} -> {:error, "#{name} went offline."}
      {:ok, %Req.Response{} = response} -> {:error, Answer.words(response)}
      {:error, %Jason.DecodeError{}} -> unreadable(name)
      {:ok, _no_map} -> unreadable(name)
      {:error, why} -> {:error, "#{name} could not be read: #{Ontic.Reason.connection(why)}."}
    end
  end

  # Without a mark it asks only who answers, and for which domains.
  defp params(nil), do: [who: true]
  defp params(mark), do: for({key, "" <> _ = value} <- mark, do: {key, value})

  defp unreadable(name), do: {:error, "#{name} sent an answer Ontic could not read."}
end
