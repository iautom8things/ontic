defmodule OnticWeb.ProjectLive.People do
  @moduledoc """
  The project's Accounts tab, `?tab=accounts` (ontic.web.project.req.account_linking):
  the Slack, Jira and GitHub accounts that wrote the project's sources
  (`Ontic.People.accounts_for_project/2`), split into those not linked yet
  and the people they are linked to (`Ontic.People.accounts_by_node/1`).
  Bots are left out, since they are not people.

    * Each account not linked yet shows its system, its handle, how many of
      the project's sources it wrote and when it was last seen, with a Link
      to person menu: the project's people of its domain, then Create new
      person, which opens a sheet that names a new person and links the
      account to it.
    * Every link runs `Ontic.People.link_account/3` as the owner. A refusal
      by the domain rule shows in the account's row.

  `OnticWeb.ProjectLive` calls `load/1` from its tab load and reloads the
  tab when a change touches accounts or nodes. This module attaches its
  own "ppl-" event hook once per page. It follows the `accounts` topic
  while the tab is open, and `leave/1` drops the topic and the tab's data.
  """
  use OnticWeb, :html

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, put_flash: 3, put_private: 3]
  import OnticWeb.ShellComponents, only: [badge: 1, named_author: 1]
  import OnticWeb.ObjectComponents, only: [ref_after: 1]

  alias Ontic.{Ontology, People, Projects, Repo, Stamp}
  alias Ontic.Ontology.{Fact, Node, Source}
  alias Ontic.Projects.Project

  @doc "Reads the tab's accounts and people. Hooks attach on the first call."
  def load(%{assigns: %{project: project}} = socket) do
    socket = hook(socket)
    previous = socket.assigns[:ppl] || %{creating: nil, form: name_form(""), refused: %{}}

    ppl = Map.merge(previous, read(project))
    unlinked_ids = MapSet.new(ppl.unlinked, & &1.id)

    assign(socket, :ppl, %{
      ppl
      | creating: if(previous.creating in unlinked_ids, do: previous.creating),
        refused: Map.filter(previous.refused, fn {id, _text} -> id in unlinked_ids end)
    })
  end

  @doc "The accounts and people that the tab of `project` lists."
  @spec read(Project.t()) :: map()
  def read(project) do
    rows = Enum.reject(People.accounts_for_project(project.id, :owner), & &1.account.is_bot)
    {unlinked, linked} = Enum.split_with(rows, &is_nil(&1.account.node_id))
    linked_people = for %{person: %Node{} = p} <- linked, uniq: true, do: p
    linked_ids = Enum.map(linked_people, & &1.id)
    accounts = People.accounts_by_node(linked_ids)

    %{
      unlinked: Enum.map(unlinked, & &1.account),
      people:
        linked_people
        |> Enum.sort_by(&String.downcase(&1.name))
        |> Enum.map(&%{person: &1, accounts: Map.get(accounts, &1.id, [])}),
      candidates: Enum.sort_by(candidates(project, linked_ids), &String.downcase(&1.name)),
      written: written(project.id),
      empty?: rows == []
    }
  end

  @doc "Leaves the tab: stops following the `accounts` topic and drops its data."
  def leave(socket) do
    if socket.private[:ppl_following],
      do: Phoenix.PubSub.unsubscribe(Ontic.PubSub, "accounts")

    socket
    |> put_private(:ppl_following, false)
    |> assign(:ppl, nil)
  end

  defp hook(socket) do
    socket =
      if socket.private[:ppl_hooked] do
        socket
      else
        socket
        |> put_private(:ppl_hooked, true)
        |> attach_hook(:people, :handle_event, &handle_event/3)
      end

    if connected?(socket) and !socket.private[:ppl_following] do
      Phoenix.PubSub.subscribe(Ontic.PubSub, "accounts")
      put_private(socket, :ppl_following, true)
    else
      socket
    end
  end

  # The standing people of the project's domain, by the rule
  # `People.link_account/3` applies, that the project owns, that a standing
  # fact of the project names or that its accounts already link to: the
  # people Link to person offers.
  defp candidates(project, linked_ids) do
    node_ids = Projects.node_ids(project)

    standing =
      from f in Fact,
        where: is_nil(f.retired_at) and f.status != :replaced,
        where:
          f.project_id == ^project.id or f.subject_id in ^node_ids or
            f.object_node_id in ^node_ids

    from(n in Node,
      left_join: np in Project,
      on: np.id == n.project_id,
      where: n.kind_key == "person" and is_nil(n.retired_at),
      where:
        n.project_id == ^project.id or n.id in ^linked_ids or
          n.id in subquery(from f in standing, select: f.subject_id) or
          n.id in subquery(
            from f in standing, where: not is_nil(f.object_node_id), select: f.object_node_id
          ),
      order_by: [asc: n.name_key]
    )
    |> in_domain(project.domain)
    |> Repo.all()
  end

  # A node of a personal project counts as personal, as in `People.link_account/3`.
  defp in_domain(query, :work),
    do: from([n, np] in query, where: n.domain == :work and (is_nil(np.id) or np.domain == :work))

  defp in_domain(query, :personal),
    do: from([n, np] in query, where: n.domain == :personal or np.domain == :personal)

  # How many of the project's sources each account wrote, by kind, in one query.
  defp written(project_id) do
    from(s in Source,
      where: s.project_id == ^project_id and not is_nil(s.author_account_id),
      group_by: [s.author_account_id, s.kind],
      order_by: [desc: count(), asc: s.kind],
      select: {s.author_account_id, s.kind, count()}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), fn {_id, kind, n} -> {kind, n} end)
  end

  defp name_form(name), do: to_form(%{"name" => name}, as: :person)

  ## Hooks

  @doc false
  def handle_event("ppl-link", %{"account" => account_id, "person" => person_id}, socket),
    do: {:halt, link(socket, account_id, person_id)}

  def handle_event("ppl-new", %{"account" => account_id}, socket),
    do: {:halt, update_ppl(socket, creating: account_id, form: name_form(""))}

  def handle_event("ppl-cancel", _params, socket),
    do: {:halt, update_ppl(socket, creating: nil)}

  def handle_event("ppl-name", %{"person" => %{"name" => name}}, socket),
    do: {:halt, update_ppl(socket, form: name_form(name))}

  def handle_event("ppl-create", %{"person" => %{"name" => name}}, socket) do
    %{project: project, ppl: %{creating: account_id}} = socket.assigns

    cond do
      is_nil(account_id) -> {:halt, socket}
      String.trim(name) == "" -> {:halt, update_ppl(socket, form: name_form(""))}
      true -> {:halt, linked(socket, account_id, create_person(project, account_id, name))}
    end
  end

  def handle_event(_event, _params, socket), do: {:cont, socket}

  defp link(%{assigns: %{project: project}} = socket, account_id, person_id),
    do: linked(socket, account_id, link_person(project, account_id, person_id))

  defp linked(socket, _account_id, {:ok, said}) do
    socket
    |> update_ppl(creating: nil, form: name_form(""))
    |> load()
    |> put_flash(:info, said)
  end

  defp linked(socket, account_id, {:error, why}), do: refuse(socket, account_id, why)

  @doc "Links the account to the person as the owner. Answers what to say, or why it was refused."
  @spec link_person(Project.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def link_person(project, account_id, person_id) do
    case People.link_account(account_id, person_id, :owner) do
      {:ok, account} ->
        name = with %Node{name: name} <- Repo.get(Node, account.node_id), do: name

        {:ok,
         "Linked #{People.system_name(account.system)} #{account.external_id} to #{name || "the person"}."}

      {:error, reason} ->
        {:error, refusal_text(reason, account_id, project)}
    end
  end

  @doc "Makes a person `name` in `project` and links the account to it, as `link_person/3` does."
  @spec create_person(Project.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  def create_person(project, account_id, name) do
    # A new person takes the project's domain, so an account seen anywhere else would refuse the
    # link after the person exists. Refuse first.
    with nil <- domain_refusal(People.domains(account_id), project.domain),
         {:ok, person} <-
           Ontology.create_node(:owner, %{
             kind: :person,
             name: String.trim(name),
             project_id: project.id
           }) do
      link_person(project, account_id, person.id)
    else
      {:error, reason} -> {:error, refusal_text(reason, project)}
      refusal -> {:error, refusal}
    end
  end

  defp refuse(socket, account_id, text) do
    update_ppl(socket,
      creating: nil,
      refused: Map.put(socket.assigns.ppl.refused, account_id, text)
    )
  end

  defp update_ppl(socket, changes),
    do: assign(socket, :ppl, Map.merge(socket.assigns.ppl, Map.new(changes)))

  defp refusal_text(:cross_domain, account_id, project) do
    domain_refusal(People.domains(account_id), project.domain) ||
      "That person belongs to the other domain. Pick someone else or create a new person."
  end

  defp refusal_text(reason, _account_id, project), do: refusal_text(reason, project)

  defp refusal_text(:not_person, _project),
    do: "That person is no longer in Ontic. Pick another person or create one."

  defp refusal_text(reason, _project) when reason in [:not_found, :unobserved],
    do: "This account is no longer seen in any source, so it can't be linked."

  defp refusal_text(_reason, _project),
    do: "That name can't be used for a person here. Try another name."

  defp domain_refusal([domain], domain), do: nil

  defp domain_refusal([_, _], _domain),
    do:
      "This account wrote in both work and personal projects, so it links to no one. Work and personal people stay apart."

  defp domain_refusal([other], _domain),
    do:
      "This account wrote only in #{other} projects, so it links only to a #{other} person. Link it from one of those projects."

  defp domain_refusal([], _domain),
    do: "This account is no longer seen in any source, so it can't be linked."

  ## Rendering

  attr :ppl, :map, required: true
  attr :project, :map, required: true

  @doc "The Accounts tab: accounts not linked yet, then the people with their linked accounts."
  def tab(assigns) do
    ~H"""
    <section id="project-accounts" class="grid min-w-0 gap-6">
      <.empty_state :if={@ppl.empty?} id="accounts-empty" icon="hero-user-circle">
        No accounts yet. People who post in this project's Slack, Jira or GitHub show up here.
      </.empty_state>
      <p
        :if={not @ppl.empty? and @ppl.unlinked == []}
        id="accounts-all-linked"
        class="flex items-center gap-2 px-1 text-body-sm text-graphite"
      >
        <.icon name="hero-check-circle-mini" class="size-4 shrink-0 text-icon" />
        Every account here is linked to a person.
      </p>
      <section :if={@ppl.unlinked != []} id="accounts-unlinked" aria-labelledby="accounts-unlinked-h">
        <h2
          id="accounts-unlinked-h"
          class="mb-2 flex items-center gap-2 px-1 text-body font-semibold tracking-snug"
        >
          Not linked yet
          <.badge id="accounts-unlinked-count" tone={:quiet}>
            {plural(length(@ppl.unlinked), "account")}
          </.badge>
        </h2>
        <ul class="flex flex-col gap-0.5 rounded-xl border border-line bg-raised p-1.5 shadow-hairline">
          <.account_row
            :for={account <- @ppl.unlinked}
            account={account}
            written={Map.get(@ppl.written, account.id, [])}
            candidates={@ppl.candidates}
            creating={@ppl.creating == account.id}
            form={@ppl.form}
            refused={@ppl.refused[account.id]}
          />
        </ul>
      </section>
      <section :if={@ppl.people != []} id="accounts-people" aria-labelledby="accounts-people-h">
        <h2
          id="accounts-people-h"
          class="mb-2 flex items-center gap-2 px-1 text-body font-semibold tracking-snug"
        >
          Linked
          <.badge id="accounts-people-count" tone={:quiet}>
            {plural(length(@ppl.people), "person", "people")}
          </.badge>
        </h2>
        <ul class="flex flex-col gap-0.5 rounded-xl border border-line bg-raised p-1.5 shadow-hairline">
          <li
            :for={%{person: person, accounts: accounts} <- @ppl.people}
            id={"person-accounts-" <> person.id}
            class="flex min-h-(--o-row) flex-col gap-1.5 rounded-lg px-3 py-2 desk:flex-row desk:items-center desk:gap-3"
          >
            <span class="min-w-0 text-body-sm desk:w-1/3 desk:shrink-0">
              <.named_author name={person.name} />
            </span>
            <ul class="flex min-w-0 flex-1 flex-wrap gap-x-4 gap-y-1">
              <li
                :for={account <- accounts}
                id={"linked-account-" <> account.id}
                class="inline-flex min-w-0 max-w-full items-center gap-1.5 text-meta text-ink-2"
              >
                <.icon name={system_icon(account.system)} class="size-4 shrink-0 text-icon" />
                {People.system_name(account.system)}
                <span class="min-w-0 truncate"><.ref_after ref={account.external_id} /></span>
              </li>
            </ul>
          </li>
        </ul>
      </section>
    </section>
    """
  end

  attr :account, :map, required: true
  attr :written, :list, required: true
  attr :candidates, :list, required: true
  attr :creating, :boolean, required: true
  attr :form, :map, required: true
  attr :refused, :string, default: nil

  defp account_row(assigns) do
    ~H"""
    <li id={"account-" <> @account.id} class="relative grid gap-2 rounded-lg px-3 py-2">
      <div class="flex min-h-(--o-row) items-start gap-3 desk:items-center">
        <span class="grid size-7 shrink-0 place-items-center rounded-md bg-well" aria-hidden="true">
          <.icon name={system_icon(@account.system)} class="size-4 text-icon" />
        </span>
        <div class="flex min-w-0 flex-1 flex-col items-start gap-2 desk:flex-row desk:items-center desk:gap-3">
          <span class="flex min-w-0 flex-col gap-0.5 self-stretch desk:flex-1">
            <span class="text-body-sm font-medium wrap-anywhere text-ink">
              {@account.external_id}
            </span>
            <span class="text-meta text-graphite">
              {seen_text(@account, @written)}
            </span>
          </span>
          <.menu
            id={"link-" <> @account.id}
            label="Link to a person"
            class="shrink-0 max-desk:self-end"
          >
            <:trigger
              label={"Link " <> @account.external_id <> " to a person"}
              chevron="hero-chevron-down-micro"
              class="inline-flex min-h-(--o-control-sm) items-center gap-1.5 rounded-md border border-edge px-3 text-meta font-semibold text-ink transition-colors duration-(--o-dur-fast) hover:bg-hover aria-expanded:bg-hover max-desk:min-h-(--o-hit)"
            >
              <.icon name="hero-link-mini" class="size-4" /> Link to person
            </:trigger>
            <:item
              :for={person <- @candidates}
              id={"link-" <> @account.id <> "-" <> person.id}
              on_pick={JS.push("ppl-link", value: %{account: @account.id, person: person.id})}
            >
              <.named_author name={person.name} />
            </:item>
            <:item
              id={"link-" <> @account.id <> "-new"}
              icon="hero-user-plus-mini"
              heading={@candidates != [] && "Someone else"}
              on_pick={JS.push("ppl-new", value: %{account: @account.id})}
            >
              Create new person…
            </:item>
          </.menu>
        </div>
      </div>
      <.refusal :if={@refused} id={"account-refused-" <> @account.id}>{@refused}</.refusal>
      <.sheet
        :if={@creating}
        id="new-person-sheet"
        close="ppl-cancel"
        anchor={"#link-" <> @account.id <> "-button"}
        focus="#new-person-name"
        role="dialog"
        aria-labelledby="new-person-title"
        class="desk:w-(--o-layout-pop)"
      >
        <p id="new-person-title" class="text-body-sm font-semibold text-ink">
          New person for {@account.external_id}
        </p>
        <.form
          for={@form}
          id="new-person-form"
          phx-change="ppl-name"
          phx-submit="ppl-create"
          class="grid gap-3"
        >
          <.input
            field={@form[:name]}
            id="new-person-name"
            label="Name"
            autocomplete="off"
            maxlength="120"
            required
          />
          <div class="flex justify-end gap-2">
            <.button type="button" intent={:tertiary} phx-click="ppl-cancel">Cancel</.button>
            <.button
              id="new-person-submit"
              type="submit"
              intent={:primary}
              disabled={String.trim(@form[:name].value || "") == ""}
              phx-disable-with="Linking…"
            >
              Create and link
            </.button>
          </div>
        </.form>
      </.sheet>
    </li>
    """
  end

  defp system_icon(system) when system in [:slack_user, :slack_bot],
    do: "hero-chat-bubble-left-right-mini"

  defp system_icon(:jira_user), do: "hero-rectangle-stack-mini"
  defp system_icon(:github_user), do: "hero-code-bracket-mini"

  defp seen_text(account, written) do
    [
      People.system_name(account.system),
      written != [] &&
        written
        |> Enum.map(fn {kind, n} -> plural(n, kind_noun(kind)) end)
        |> words(),
      "last seen " <> Stamp.at(account.last_seen)
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp kind_noun(:slack_message), do: "message"
  defp kind_noun(:slack_thread), do: "thread"
  defp kind_noun(:jira_issue), do: "issue"
  defp kind_noun(:jira_comment), do: "comment"
  defp kind_noun(_kind), do: "item"

  defp words([one]), do: one
  defp words(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  defp plural(n, one, many \\ nil)
  defp plural(1, one, _many), do: "1 #{one}"
  defp plural(n, one, nil), do: "#{n} #{one}s"
  defp plural(n, _one, many), do: "#{n} #{many}"
end
