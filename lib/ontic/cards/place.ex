defmodule Ontic.Cards.Place do
  @moduledoc """
  Who may answer a question about a card, and what Ontic may read for it
  (ontic.attention.card_ask_domain). A work card never reaches a personal login, nor a personal
  card a work one.

    * A card has the domain that its project and its session agree on. Of a message between the
      two domains it is the sender's, and only the sender's side is read.
    * A card of Ontic's own agents outside any project has the domain of their login, and no
      file is read for it.
    * A card that comes from nobody Ontic knows, such as one of mcpd, has none. The owner picks
      it once, and on a machine with one domain it is that one.
    * The login and the model are the owner's pick for that domain (`Ontic.Cards.Model`). Without
      one the login is the one that raised the card when it is of that domain, else this machine's
      default Claude and then Codex login of it. A login with no mark counts as a default only on
      a machine with one domain.
    * A card of a linked machine that has no such login is answered by this machine's pick or its default one.
      The linked machine says which domain the card has.
  """
  alias Ontic.Attention.Row
  alias Ontic.Cards.Model
  alias Ontic.{Domains, Files, HostCatalog, Instances, Projects, Repo}
  alias Ontic.Harness.Models
  alias Ontic.House.Runner
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Profiles
  alias Ontic.Sessions.Session
  alias OnticWeb.DomainFocus
  alias OnticWeb.Peer.Scope

  import Ecto.Query, only: [from: 2]

  @enforce_keys [:domain, :harness, :profile, :model]
  defstruct [:domain, :harness, :profile, :model, :session, folders: []]

  @type t :: %__MODULE__{
          domain: Domains.domain(),
          harness: :claude | :codex,
          profile: String.t(),
          model: String.t(),
          session: Session.t() | nil,
          folders: [Path.t()]
        }

  @doc """
  The place where a question about `row` is answered. `{:pick, domains}` when the owner has to
  say whether it is work or personal, which `picked` then holds. `{:error, words}` when nobody
  may answer it here.
  """
  @spec of(Row.t(), Domains.domain() | nil) ::
          {:ok, t()} | {:pick, [Domains.domain()]} | {:error, String.t()}
  def of(row, picked \\ nil)

  def of(%Row{source: :peer, data: data}, _picked) do
    with domain when domain != nil <- data[:asks_domain],
         {:ok, {harness, profile, model}} <- login(domain, nil) do
      {:ok, %__MODULE__{domain: domain, harness: harness, profile: profile, model: model}}
    else
      nil -> unknown()
      error -> error
    end
  end

  def of(%Row{} = row, picked) do
    with {:ok, source} <- source(row, picked),
         {:ok, {harness, profile, model}} <- login(source.domain, source.session) do
      {:ok,
       struct!(__MODULE__, Map.merge(source, %{harness: harness, profile: profile, model: model}))}
    end
  end

  @doc "What an answer about `row` may be read from here, whoever gives it."
  @spec source(Row.t(), Domains.domain() | nil) ::
          {:ok, %{domain: Domains.domain(), session: Session.t() | nil, folders: [Path.t()]}}
          | {:pick, [Domains.domain()]}
          | {:error, String.t()}
  def source(%Row{} = row, picked \\ nil) do
    session = session(row)

    with {:ok, domain, own?} <- domain(row, session, lookup([row]), picked) do
      folders = if own?, do: [], else: folders(row, session, domain)
      {:ok, %{domain: domain, session: session, folders: folders}}
    end
  end

  @doc "Which of `domains` have a login here that may answer about a linked machine's card."
  @spec answers([Domains.domain()]) :: [Domains.domain()]
  def answers(domains),
    do: for(domain <- Enum.uniq(domains), chosen(domain) || default(domain), do: domain)

  @doc """
  The domain of each of the waiting `rows` by its id, without those that Ontic cannot tell and
  those whose session is of the other domain.
  """
  @spec domains([Row.t()]) :: %{String.t() => Domains.domain()}
  def domains([]), do: %{}

  def domains(rows) do
    sessions = sessions(rows)
    lookup = lookup(rows)

    for row <- rows,
        session <- [sessions[session_id(row)]],
        {:ok, domain, _own?} <- [domain(row, session, lookup, nil)],
        agrees?(session, domain),
        into: %{},
        do: {row.id, domain}
  end

  defp agrees?(nil, _domain), do: true

  defp agrees?(session, domain),
    do: Enum.all?([session.domain, Scope.session_domain(session)], &(&1 in [nil, domain]))

  @doc """
  Which of the waiting `rows` nobody here may answer a question about, as the id of each with why,
  and with its domain when only a login is missing. A card says so before the owner types. All
  rows are looked at in one go.
  """
  @spec nobody([Row.t()]) :: %{String.t() => {String.t(), Domains.domain() | nil}}
  def nobody([]), do: %{}

  def nobody(rows) do
    sessions = sessions(rows)
    lookup = lookup(rows)

    asked =
      for row <- rows do
        session = sessions[session_id(row)]
        {row.id, session, domain(row, session, lookup, nil)}
      end

    domains =
      Enum.flat_map(asked, fn
        {_id, _session, {:ok, domain, _own?}} -> [domain]
        {_id, _session, {:pick, domains}} -> domains
        _unknown -> []
      end)

    logins = Map.new(Enum.uniq(domains), &{&1, chosen(&1) || default(&1)})

    for {id, session, domain} <- asked, why = nobody(domain, session, logins), into: %{} do
      {id, why}
    end
  end

  defp nobody({:error, why}, _session, _logins), do: {why, nil}

  defp nobody({:ok, domain, _own?}, session, logins),
    do:
      if(logins[domain] == nil and raised_on(domain, session) == nil,
        do: {no_login(domain), domain}
      )

  defp nobody({:pick, domains}, _session, logins),
    do: if(Enum.all?(domains, &(logins[&1] == nil)), do: {no_login(nil), nil})

  defp sessions(rows) do
    ids = for row <- rows, id = session_id(row), uniq: true, do: id
    Map.new(Repo.all(from s in Session, where: s.id in ^ids), &{&1.id, &1})
  end

  defp session(%Row{} = row), do: with("" <> _ = id <- session_id(row), do: Repo.get(Session, id))

  defp session_id(%Row{data: data}) do
    case data do
      %{hold: %{session_id: id}} -> id
      %{item: %{refs: refs}} -> refs["session_id"]
      %{proposal: %{session_id: id}} -> id
      _none -> nil
    end
  end

  defp lookup(rows),
    do: DomainFocus.lookup(sessions: DomainFocus.row_sessions(rows), boards: false)

  defp domain(
         %Row{data: %{hold: %{kind: :cross_domain, payload: payload}}},
         session,
         _lookup,
         _picked
       ) do
    case Enum.find([:work, :personal], &(to_string(&1) == payload["sender_domain"])) do
      domain when domain != nil and session != nil -> {:ok, domain, false}
      _unknown -> unknown()
    end
  end

  defp domain(row, session, lookup, picked) do
    cond do
      domain = Scope.row_domain(row, lookup) -> {:ok, domain, false}
      own_agent?(row, lookup) and session != nil -> {:ok, login_domain(session), true}
      session == nil and from_nobody?(row) -> picked(picked)
      true -> unknown()
    end
  end

  defp unknown do
    {:error, "Ontic cannot tell whether this is work or personal, so it asks no agent about it."}
  end

  defp login_domain(%Session{harness: harness, profile: profile}),
    do: Domains.domain_of({harness, profile})

  defp own_agent?(%Row{data: data}, lookup) do
    case data[:hold] || data[:item] do
      %{project_id: nil, agent_id: "" <> _ = id} -> MapSet.member?(lookup.own, id)
      _other -> false
    end
  end

  defp from_nobody?(%Row{data: data}) do
    case data[:hold] || data[:item] do
      nil -> data[:proposal] == nil and data[:waiting] == nil
      thing -> thing.project_id == nil and thing.agent_id == nil
    end
  end

  defp picked(picked) do
    case Instances.local_domains() do
      [only] -> {:ok, only, false}
      domains when picked == nil -> {:pick, domains}
      domains -> if picked in domains, do: {:ok, picked, false}, else: unknown()
    end
  end

  defp login(domain, session) do
    case chosen(domain) || raised_on(domain, session) || default(domain) do
      nil -> {:error, no_login(domain)}
      login -> {:ok, login}
    end
  end

  defp no_login(domain),
    do:
      "This machine has no #{domain && "#{domain} "}login of Claude or Codex that could answer this."

  defp chosen(domain) do
    with %{harness: harness, profile: profile, model: model} <- Model.setting(domain).now,
         do: {harness, profile, model}
  end

  defp default(domain) do
    marks = Domains.snapshot(domain)
    default(marks, domain, :claude) || default(marks, domain, :codex)
  end

  defp raised_on(domain, %Session{harness: harness, profile: profile, model: model}) do
    if harness in Runner.harnesses() and Domains.refusal({harness, profile}) == nil and
         Domains.fits?(domain, {harness, profile}) and Profiles.installed?(harness, profile) and
         not HostCatalog.signed_out?(HostCatalog.snapshot(), harness, profile),
       do: {harness, profile, model || Models.default_model(harness)}
  end

  defp raised_on(_domain, nil), do: nil

  # `default_profile/2` gives a login of the other domain when there is no better one.
  defp default(marks, domain, harness) do
    profile = Domains.default_profile(harness, domain)
    login = {harness, profile}

    if profile && ours?(marks, domain, login) && Domains.automatic?(marks, login),
      do: {harness, profile, Models.default_model(harness)}
  end

  defp ours?(marks, domain, login) do
    case Domains.mapped_domain(marks, login) do
      nil -> Instances.local_domains() == [domain]
      marked -> marked == domain
    end
  end

  # The folder where the agent worked comes first, since a worker's has the newest files.
  defp folders(row, session, domain) do
    repos =
      case project(row, session) do
        %Project{domain: ^domain} = project -> Files.repos(project)
        _none_or_other -> []
      end

    Enum.uniq(worked_in(session, domain) ++ repos)
  end

  defp worked_in(nil, _domain), do: []

  defp worked_in(%Session{} = session, domain) do
    folder = session.worktree || session.cwd
    if folder && Scope.session_domain(session) == domain, do: [folder], else: []
  end

  defp project(%Row{data: data}, session) do
    made = data[:hold] || data[:item] || data[:proposal]
    id = (made && made.project_id) || (session && session.project_id)
    id && Projects.get(id, as: :owner)
  end
end
