defmodule OnticWeb.LinkedAccounts do
  @moduledoc """
  The accounts that wrote the sources of a project on a linked machine, and the people they are
  linked to (ontic.web.project.req.linked_accounts). `OnticWeb.Peer.ProjectController` answers with
  `answer/2` and `run/3`, in the domains the link serves. `read/2` and `act/3` ask it from the other
  side, in the shape `OnticWeb.ProjectLive.People` draws.
  """
  alias Ontic.Ontology.Node
  alias Ontic.People.Account
  alias OnticWeb.{LinkedAsk, LinkedProjects}
  alias OnticWeb.ProjectLive.People

  @what "accounts"
  @systems [:slack_user, :slack_bot, :jira_user, :github_user]
  @kinds Ecto.Enum.values(Ontic.Ontology.Source, :kind)

  ## The machine that answers

  @doc "The accounts and people of project `slug` here."
  @spec answer(String.t(), LinkedProjects.domains()) :: {:ok, map()} | :none
  def answer(slug, domains) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      found = People.read(project)
      only = only(domains)
      people = for row <- found.people, seen?(row.person, only), do: row
      candidates = for person <- found.candidates, seen?(person, only), do: person

      {:ok,
       %{
         "unlinked" =>
           for(
             a <- found.unlinked,
             do: Map.put(account(a), "written", written(found.written[a.id]))
           ),
         "people" =>
           for(
             row <- people,
             do: Map.put(person(row.person), "accounts", Enum.map(row.accounts, &account/1))
           ),
         "candidates" => Enum.map(candidates, &person/1)
       }}
    end
  end

  defp only(domains),
    do: with([_one, _other] <- Enum.uniq(domains), do: nil, else: ([one] -> one))

  defp seen?(%Node{domain: domain}, only), do: only == nil or domain == only

  defp account(a),
    do: %{
      "id" => a.id,
      "system" => a.system,
      "external_id" => a.external_id,
      "last_seen" => a.last_seen
    }

  defp person(node), do: %{"id" => node.id, "name" => node.name}
  defp written(kinds), do: for({kind, n} <- kinds || [], do: [kind, n])

  @doc """
  Links the account `account` of the project to `person`, one that the tab offers, or to a new one
  with `name`. A link for one domain is not told in which other domain an account wrote.
  """
  @spec run(String.t(), map(), LinkedProjects.domains()) ::
          {:ok, String.t()} | {:error, String.t()} | :none
  def run(slug, %{"account" => id} = params, domains) when is_binary(id) do
    with {:ok, project} <- LinkedProjects.shared(slug, domains) do
      only = only(domains)
      found = People.read(project)

      cond do
        not Enum.any?(found.unlinked, &(&1.id == id)) ->
          {:error, "That account is not there any more, or is linked by now."}

        only != nil and Enum.any?(Ontic.People.domains(id), &(&1 != only)) ->
          {:error, "This account can only be linked on its own machine."}

        true ->
          link(project, id, params, for(p <- found.candidates, seen?(p, only), do: p.id))
      end
    end
  end

  def run(_slug, _params, _domains), do: {:error, "Name an account, and a person."}

  defp link(project, id, %{"person" => person}, offered) do
    if person in offered,
      do: People.link_person(project, id, person),
      else: {:error, "That person is no longer in Ontic. Pick another person or create one."}
  end

  defp link(project, id, %{"name" => name}, _offered) when is_binary(name) do
    case String.slice(String.trim(name), 0, 120) do
      "" -> {:error, "Write a name first."}
      name -> People.create_person(project, id, name)
    end
  end

  defp link(_project, _id, _params, _offered), do: {:error, "Name an account, and a person."}

  ## The machine that asks

  @doc "The accounts and people of project `slug` of the machine `name`."
  @spec read(String.t(), String.t()) ::
          {:ok, map()} | {:gone, String.t()} | {:error, String.t()}
  def read(name, slug) do
    with {:ok, json} <- LinkedProjects.ask(name, slug, "accounts", @what) do
      unlinked = for row <- list(json["unlinked"]), account = account_of(row), do: {account, row}

      people =
        for %{"id" => id, "name" => name} = row <- list(json["people"]),
            person = person_of(id, name) do
          %{
            person: person,
            accounts: Enum.filter(Enum.map(list(row["accounts"]), &account_of/1), & &1)
          }
        end

      {:ok,
       %{
         unlinked: for({account, _row} <- unlinked, do: account),
         written:
           Map.new(unlinked, fn {account, row} -> {account.id, written_of(row["written"])} end),
         people: people,
         candidates:
           for(
             %{"id" => id, "name" => name} <- list(json["candidates"]),
             person = person_of(id, name),
             do: person
           ),
         empty?: unlinked == [] and people == []
       }}
    end
  end

  @doc "Sends the owner's link to the machine `name`, once. Answers what to say."
  @spec act(String.t(), String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def act(name, slug, params) do
    case LinkedAsk.post(name, LinkedProjects.path(slug, "accounts"), params) do
      {:ok, %{"said" => said}} when is_binary(said) -> {:ok, said}
      {:ok, _unreadable} -> {:error, LinkedAsk.undone(name, :late)}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  defp account_of(%{"id" => id, "external_id" => "" <> _ = handle} = row) do
    system = Enum.find(@systems, &(to_string(&1) == row["system"]))

    with true <- system != nil,
         {:ok, id} <- Ecto.UUID.cast(id),
         {:ok, seen, _offset} <- DateTime.from_iso8601(to_string(row["last_seen"])) do
      %Account{id: id, system: system, external_id: handle, last_seen: seen}
    else
      _unreadable -> nil
    end
  end

  defp account_of(_row), do: nil

  defp person_of(id, name) do
    with true <- is_binary(name), {:ok, id} <- Ecto.UUID.cast(id) do
      %{id: id, name: name}
    else
      _unreadable -> nil
    end
  end

  defp written_of(rows) do
    for [kind, n] when is_integer(n) <- list(rows),
        do: {Enum.find(@kinds, :manual, &(to_string(&1) == kind)), n}
  end

  defp list(value), do: if(is_list(value), do: value, else: [])
end
