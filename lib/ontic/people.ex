defmodule Ontic.People do
  @moduledoc """
  External accounts observed in sources, and the person each one belongs to.

    * `observe!/4` records an author inside the caller's ledger change. A
      refresh observes each author once per tick over the times it saw
      them, so a busy channel moves `last_seen` once, not once per message.
    * `link_account/3` links an account to a person node, as the owner says.
      Nothing links an account by name. An account takes the domain of the
      projects whose sources it wrote, so a work account never links to a
      personal person, and one seen in both domains links to no one.
    * `accounts_by_node/1` and `accounts_for_project/2` read accounts back
      in one query each, for briefs and the ontology tools.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [greatest: 2, least: 2]

  alias Ontic.{Ledger, Ontology, Repo}
  alias Ontic.Ontology.{Node, Source}
  alias Ontic.People.Account
  alias Ontic.Projects.Project

  # SQLite has no NULLS NOT DISTINCT, so its index holds a missing workspace as ''.
  @account_key if Application.compile_env(:ontic, :db, :postgres) == :sqlite,
                 do: {:unsafe_fragment, "(system, coalesce(workspace, ''), external_id)"},
                 else: [:system, :workspace, :external_id]

  @doc """
  The account key `{system, raw}` an author of a `source` kind (slack or
  jira, as an atom or a string) names, or nil: a Slack id is a user or a
  bot, a bare Slack username names none, and any Jira author is a Jira user.
  """
  @spec author_key(atom() | String.t(), String.t() | nil) :: {atom(), String.t()} | nil
  def author_key(source, raw) when source in [:slack, "slack"] and is_binary(raw) do
    case Account.slack_system(raw) do
      nil -> nil
      system -> {system, raw}
    end
  end

  def author_key(source, raw) when source in [:jira, "jira"] and is_binary(raw),
    do: {:jira_user, raw}

  def author_key(_source, _raw), do: nil

  @doc """
  Records the author `raw` of a `source` kind seen at `at` inside an open
  ledger change, or returns nil when it names no account (`author_key/2`).
  """
  @spec observe_author!(atom() | String.t(), String.t() | nil, DateTime.t() | nil) ::
          Account.t() | nil
  def observe_author!(source, raw, %DateTime{} = at) do
    case author_key(source, raw) do
      {system, raw} -> observe!(system, raw, at, at)
      nil -> nil
    end
  end

  def observe_author!(_source, _raw, _at), do: nil

  @doc "Records a Slack author inside an open ledger change, or returns nil without an id."
  @spec observe_slack!(String.t() | nil, DateTime.t() | nil) :: Account.t() | nil
  def observe_slack!(raw, at), do: observe_author!(:slack, raw, at)

  @doc """
  Records the account `raw` of `system` inside an open ledger change, seen
  from `first` to `last`. A sighting inside the range it already spans
  writes nothing, so a repeat adds no change row.
  """
  @spec observe!(Account.t() | atom(), String.t(), DateTime.t(), DateTime.t()) :: Account.t()
  def observe!(system, raw, %DateTime{} = first, %DateTime{} = last) when is_binary(raw) do
    first = usec(first)
    last = usec(last)

    extend_times =
      from a in Account,
        where: a.first_seen > ^first or a.last_seen < ^last,
        update: [
          set: [
            first_seen: least(a.first_seen, fragment("EXCLUDED.first_seen")),
            last_seen: greatest(a.last_seen, fragment("EXCLUDED.last_seen")),
            updated_at: fragment("EXCLUDED.updated_at")
          ]
        ]

    Repo.insert!(
      %Account{
        system: system,
        external_id: raw,
        is_bot: system == :slack_bot,
        first_seen: first,
        last_seen: last
      },
      conflict_target: @account_key,
      on_conflict: extend_times,
      allow_stale: true
    )

    Repo.one!(
      from a in Account,
        where: a.system == ^system and is_nil(a.workspace) and a.external_id == ^raw
    )
  end

  @doc """
  Observes every author of `sightings`, `{system, raw, at}` each, once per
  account over the earliest and latest time it was seen. Returns the
  accounts by `{system, raw}`.
  """
  @spec observe_all!([{atom(), String.t(), DateTime.t()}]) :: %{
          {atom(), String.t()} => Account.t()
        }
  def observe_all!(sightings) do
    sightings
    |> Enum.group_by(fn {system, raw, _at} -> {system, raw} end, fn {_s, _r, at} -> at end)
    |> Map.new(fn {{system, raw} = key, times} ->
      first = Enum.min(times, DateTime)
      last = Enum.max(times, DateTime)
      {key, observe!(system, raw, first, last)}
    end)
  end

  @doc """
  The domains an account was seen in: those of the projects whose sources
  it wrote.
  """
  @spec domains(String.t()) :: [:work | :personal]
  def domains(account_id) do
    Repo.all(
      from s in Source,
        join: p in Project,
        on: p.id == s.project_id,
        where: s.author_account_id == ^account_id,
        distinct: true,
        select: p.domain,
        order_by: p.domain
    )
  end

  @doc """
  Links account `account_id` to the person node `node_id` in one change by
  `actor`. Refuses with `{:error, :cross_domain}` when the account was seen
  in another domain than the person's, or in both; with
  `{:error, :unobserved}` when no source shows where it was seen; with
  `{:error, :not_person}` for a node that is not a standing person; and with
  `{:error, :not_found}` for an unknown account. Linking it again to the
  same person writes nothing.
  """
  @spec link_account(String.t(), String.t(), Ledger.actor()) ::
          {:ok, Account.t()} | {:error, term()}
  def link_account(account_id, node_id, actor) do
    with %Account{} = account <- get(account_id) || {:error, :not_found},
         {:ok, person} <- person(node_id),
         :ok <- same_domain(domains(account.id), node_domain(person)) do
      if account.node_id == person.id do
        {:ok, account}
      else
        actor
        |> Ledger.transact(
          "Linked a #{system_name(account.system)} account to #{person.name}",
          fn _ ->
            {:ok, account |> Ecto.Changeset.change(node_id: person.id) |> Repo.update!()}
          end
        )
        |> case do
          {:ok, {_change, account}} -> {:ok, account}
          {:error, _reason} = error -> error
        end
      end
    end
  end

  @doc "The accounts linked to a person node, oldest first."
  @spec accounts_for(String.t()) :: [Account.t()]
  def accounts_for(node_id) do
    Repo.all(from a in Account, where: a.node_id == ^node_id, order_by: [asc: a.first_seen])
  end

  @doc """
  The accounts linked to each of `node_ids`, oldest first, by node id, in
  one query. A node with none is left out.
  """
  @spec accounts_by_node([String.t()]) :: %{String.t() => [Account.t()]}
  def accounts_by_node([]), do: %{}

  def accounts_by_node(node_ids) do
    Repo.all(
      from a in Account,
        where: a.node_id in ^Enum.uniq(node_ids),
        order_by: [asc: a.first_seen, asc: a.external_id]
    )
    |> Enum.group_by(& &1.node_id)
  end

  @doc "The names of the people linked to these Slack user ids, by id. An id with none is left out."
  @spec slack_names([String.t()]) :: %{String.t() => String.t()}
  def slack_names([]), do: %{}

  def slack_names(ids) do
    Map.new(
      Repo.all(
        from a in Account,
          join: n in Node,
          on: n.id == a.node_id,
          where: a.system == :slack_user and a.external_id in ^Enum.uniq(ids),
          select: {a.external_id, n.name}
      )
    )
  end

  @doc """
  The accounts that wrote sources of project `project_id`, last seen
  first, each with the person it is linked to when `scope` (`:owner`,
  `{:agent, :work}` or `{:agent, :personal}`) sees that person, else nil.
  """
  @spec accounts_for_project(String.t(), term()) :: [
          %{account: Account.t(), person: Node.t() | nil}
        ]
  def accounts_for_project(project_id, scope) do
    accounts =
      Repo.all(
        from a in Account,
          where:
            a.id in subquery(
              from s in Source,
                where: s.project_id == ^project_id and not is_nil(s.author_account_id),
                select: s.author_account_id
            ),
          order_by: [desc: a.last_seen, asc: a.external_id]
      )

    people =
      accounts
      |> Enum.map(& &1.node_id)
      |> Enum.reject(&is_nil/1)
      |> Ontology.visible_nodes(as: scope)

    for account <- accounts,
        do: %{account: account, person: account.node_id && people[account.node_id]}
  end

  @doc "How an account reads beside its person: its system's name and its id."
  @spec handle(Account.t()) :: %{system: String.t(), id: String.t()}
  def handle(%Account{} = account),
    do: %{system: system_name(account.system), id: account.external_id}

  @doc "How a system reads: Slack, Jira or GitHub."
  @spec system_name(atom()) :: String.t()
  def system_name(system) when system in [:slack_user, :slack_bot], do: "Slack"
  def system_name(:jira_user), do: "Jira"
  def system_name(:github_user), do: "GitHub"

  defp get(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get(Account, id)
      :error -> nil
    end
  end

  defp person(id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Node{kind_key: "person", retired_at: nil} = node <- Repo.get(Node, id) do
      {:ok, node}
    else
      _ -> {:error, :not_person}
    end
  end

  # A node of a personal project counts as personal whatever its own
  # domain says, as reads do.
  defp node_domain(%Node{project_id: nil, domain: domain}), do: domain

  defp node_domain(%Node{project_id: project_id, domain: domain}) do
    case Repo.get(Project, project_id) do
      %Project{domain: :personal} -> :personal
      _ -> domain
    end
  end

  defp same_domain([], _domain), do: {:error, :unobserved}
  defp same_domain([domain], domain), do: :ok
  defp same_domain(_domains, _domain), do: {:error, :cross_domain}

  defp usec(%DateTime{microsecond: {microseconds, _}} = at),
    do: %{at | microsecond: {microseconds, 6}}
end
