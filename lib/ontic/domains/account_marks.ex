defmodule Ontic.Domains.AccountMarks do
  @moduledoc """
  Gives the Work and Personal marks to accounts (ontic.domains.account_marks). The owner
  marks a profile once, and every profile signed in to its account carries the mark, here
  and on each linked machine.

  `profile_domains` stays what everything else reads. `sync/0` finds the best mark of each
  account signed in here and writes it to its profiles: the owner's before the system's, then
  the newest. It looks at the account's last mark, the owner's marks the linked machines
  send, and marks made on a profile whose account was not known yet. When a profile
  signs in to another account it takes that one's mark, or none. A machine linked for one
  domain knows only half of the accounts, so its mark fills in a missing one and never
  changes one.

  The server runs `sync/0` after a scan of this machine, news from a linked one and a
  change of a mark. A login with no known account keeps the mark of its profile.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Domains, HostCatalog, Logins, Repo}
  alias Ontic.Domains.{AccountMark, ProfileDomain}
  alias Ontic.Fleet.Store
  alias Ontic.Ledger.Change

  require Logger

  @wait 500

  @type mark :: %{domain: Domains.domain(), by_owner: boolean(), marked_at: DateTime.t()}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    for topic <- [HostCatalog.topic(), Ontic.Fleet.Peer.topic(), "profiles"],
        do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

    {:ok, later(%{timer: nil})}
  end

  @impl true
  def handle_info(:sync, state) do
    sync()
    {:noreply, %{state | timer: nil}}
  rescue
    error ->
      Logger.warning("The marks of the accounts did not sync: #{Exception.message(error)}")
      {:noreply, %{state | timer: nil}}
  end

  def handle_info(_news, state), do: {:noreply, later(state)}

  defp later(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :sync, @wait)}

  defp later(state), do: state

  @doc "The owner's marks of `keys`, as this machine tells a linked one."
  @spec by_owner([String.t()]) :: %{String.t() => mark()}
  def by_owner(keys) do
    for {key, %{by_owner: true} = mark} <- stored(keys), into: %{}, do: {key, mark}
  end

  @doc """
  The owner marks `login` as `domain`: its account takes the mark with all its profiles here, and
  an agent on a login that is not here moves (`Ontic.Agents.ProfileMoves`).
  """
  @spec mark(Domains.profile(), Domains.domain()) :: {:ok, ProfileDomain.t()} | {:error, term()}
  def mark(login, domain) do
    with {:ok, _row} = marked <- Domains.set_profile_domain(:owner, login, domain) do
      sync()
      Agents.ProfileMoves.run()
      marked
    end
  end

  @doc "Gives each account signed in here its best mark, and its profiles that mark."
  @spec sync() :: :ok
  def sync do
    accounts =
      for(%{key: key} = login <- Logins.here(), is_binary(key), do: login)
      |> Enum.group_by(& &1.key, &{&1.harness, &1.profile})

    if accounts != %{} do
      stored = stored(Map.keys(accounts))
      {whole, one_domain} = Enum.split_with(Store.list(), &match?([_, _ | _], &1.allowed_domains))
      {whole, one_domain} = {marks_of(whole), marks_of(one_domain)}
      rows = Map.new(Repo.all(ProfileDomain), &{{&1.harness, &1.profile}, &1})

      for {key, pairs} <- accounts do
        known =
          [stored[key] | Map.get(whole, key, [])] ++ Enum.map(pairs, &made_on(&1, rows[&1], key))

        best = best(known) || best(Map.get(one_domain, key, []))

        if best && best != stored[key], do: save!(key, best)
        for pair <- pairs, do: Domains.follow_account(pair, rows[pair], key, best && best.domain)
      end
    end

    :ok
  end

  defp marks_of(peers), do: peers |> Logins.linked() |> Enum.group_by(& &1.key, & &1.mark)

  # The owner's before the system's, then the newest. A tie counts as work, as
  # an unmarked profile does.
  defp best(marks) do
    marks
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(
      &{&1.by_owner, DateTime.to_unix(&1.marked_at, :microsecond), &1.domain == :work},
      fn -> nil end
    )
  end

  # The mark a profile brings to its account: one that no account has yet. A profile
  # that left another account brings only what the owner's own table says of it.
  defp made_on(_pair, %ProfileDomain{account_key: key}, key), do: nil

  defp made_on(_pair, %ProfileDomain{account_key: nil, domain: domain} = row, _key)
       when domain != nil do
    Map.put(author(row), :domain, domain)
  end

  defp made_on({harness, name}, _row, _key) do
    with {_, _, domain} <- List.keyfind(of_harness(harness), name, 1),
         do: %{domain: domain, by_owner: false, marked_at: ~U[1970-01-01 00:00:00.000000Z]}
  end

  defp of_harness(harness), do: Enum.filter(Domains.table(), &(elem(&1, 0) == harness))

  @doc "Whether the owner or an agent gave `row` its mark, on the profile or on its account."
  @spec by_hand?(ProfileDomain.t()) :: boolean()
  def by_hand?(%ProfileDomain{account_key: key} = row) do
    match?(%{kind: :agent}, last_mark(row)) or author(row).by_owner or
      (key != nil and match?(%{^key => %{by_owner: true}}, stored([key])))
  end

  # Who marked the profile last and when, from the ledger. The seeds and the login the
  # first agents start on are the system's.
  defp author(%ProfileDomain{inserted_at: inserted_at} = row) do
    case last_mark(row) do
      nil -> %{by_owner: false, marked_at: inserted_at}
      last -> %{by_owner: last.kind == :owner and not first_agents?(last), marked_at: last.at}
    end
  end

  defp last_mark(%ProfileDomain{id: id} = row) do
    changes =
      Repo.all(
        from c in Change,
          join: r in "change_rows",
          on: type(r.change_id, Ecto.UUID) == c.id,
          where: r.table_name == "profile_domains" and r.row_id == ^id,
          order_by: [desc: c.at],
          select: %{kind: c.actor_kind, at: c.at, op: r.op, reason: c.reason}
      )

    Enum.find(changes, &String.starts_with?(&1.reason || "", "Mapped ")) || before(row)
  end

  # Antigravity's login took its mark over from its old name, and who made it goes along.
  defp before(%ProfileDomain{harness: :antigravity, profile: "default", domain: domain}) do
    old = Repo.get_by(ProfileDomain, harness: :antigravity, profile: "personal", domain: domain)
    old && last_mark(old)
  end

  defp before(_row), do: nil

  # Before 2026-12-27 the first agents' login was marked in the owner's name, right
  # before the plain chat agent was made.
  defp first_agents?(%{op: "INSERT", at: at}) do
    case Agents.get("plain") do
      %{inserted_at: made} -> DateTime.diff(made, at, :millisecond) in 0..10_000
      nil -> false
    end
  end

  defp first_agents?(_update), do: false

  defp stored(keys) do
    for mark <- Repo.all(from m in AccountMark, where: m.key in ^keys),
        into: %{},
        do: {mark.key, Map.take(mark, [:domain, :by_owner, :marked_at])}
  end

  defp save!(key, mark) do
    Repo.insert!(struct!(AccountMark, Map.put(mark, :key, key)),
      on_conflict: {:replace, [:domain, :by_owner, :marked_at]},
      conflict_target: :key
    )
  end
end
