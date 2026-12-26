defmodule OnticWeb.InstancesLive.GithubSheet do
  @moduledoc """
  The sheet that says which GitHub account reads each domain's repos
  (ontic.platform.github_accounts). It tells the page
  `{:github_accounts, :saved | :closed}`.

  An account gh is not signed in to is saved all the same, and shows the
  command that signs in, which is the owner's own step.
  """
  use OnticWeb, :live_component

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.GithubAccounts

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    form = Map.new(assigns.domains, &{to_string(&1), GithubAccounts.saved(&1) || ""})

    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:form, fn -> form end)
     |> assign_new(:errors, fn -> %{} end)
     |> assign_new(:signed_in, fn -> nil end)
     |> check()}
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"github" => params}, socket),
    do: {:noreply, socket |> assign(errors: %{}) |> update(:form, &merge(&1, params))}

  def handle_event("save", %{"github" => params}, socket) do
    form = merge(socket.assigns.form, params)

    case GithubAccounts.save(Map.new(socket.assigns.domains, &{&1, form[to_string(&1)]})) do
      :ok ->
        send(self(), {:github_accounts, :saved})
        {:noreply, socket |> assign(form: form, errors: %{}) |> check()}

      {:error, errors} ->
        {:noreply, assign(socket, form: form, errors: errors)}
    end
  end

  def handle_event("check", _params, socket), do: {:noreply, check(socket)}

  def handle_event("close", _params, socket) do
    send(self(), {:github_accounts, :closed})
    {:noreply, socket}
  end

  @impl Phoenix.LiveComponent
  def handle_async(:check, {:ok, signed_in}, socket),
    do: {:noreply, assign(socket, signed_in: signed_in)}

  def handle_async(:check, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, signed_in: %{})}

  # Asks gh about the accounts in use, not the ones being typed.
  defp check(socket) do
    logins = socket.assigns.domains |> Enum.map(&GithubAccounts.get/1) |> Enum.uniq()

    socket
    |> assign(signed_in: nil)
    |> start_async(:check, fn ->
      for login <- logins, login, into: %{}, do: {login, GithubAccounts.signed_in?(login)}
    end)
  end

  defp merge(form, params) do
    typed = for {domain, _} <- form, is_binary(params[domain]), do: {domain, params[domain]}
    Map.merge(form, Map.new(typed))
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    accounts =
      for domain <- assigns.domains do
        login = GithubAccounts.get(domain)

        %{
          domain: domain,
          login: login,
          configured: GithubAccounts.configured(domain),
          signed_in: login && assigns.signed_in && Map.get(assigns.signed_in, login)
        }
      end

    assigns =
      assign(assigns,
        accounts: accounts,
        sign_in?: Enum.any?(accounts, &(&1.signed_in == false))
      )

    ~H"""
    <div>
      <.sheet
        id="github-sheet"
        desk={:drawer}
        close={JS.push("close", target: @myself)}
        pad={false}
        role="dialog"
        aria-labelledby="github-sheet-title"
      >
        <.form
          for={%{}}
          as={:github}
          id="github-form"
          phx-change="change"
          phx-submit="save"
          phx-target={@myself}
          autocomplete="off"
          class="grid min-h-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pt-2 pb-safe-sheet desk:pt-3.5 desk:pb-4"
        >
          <header class="flex items-center justify-between gap-2">
            <h2 id="github-sheet-title" class="text-title font-semibold text-ink">
              GitHub accounts
            </h2>
            <.icon_button
              id="github-close"
              icon="hero-x-mark-mini"
              label="Close"
              size="sm"
              phx-click={JS.push("close", target: @myself)}
            />
          </header>
          <p class="text-body-sm text-ink-2">
            Ontic watches pull requests and reads their text with these accounts.
          </p>

          <div :for={account <- @accounts} class="grid grid-cols-1 gap-1">
            <.input
              id={"github-#{account.domain}"}
              name={"github[#{account.domain}]"}
              value={@form[to_string(account.domain)]}
              label={"#{domain_label(account.domain)} repos"}
              placeholder={account.configured || "octocat"}
              autocapitalize="none"
              spellcheck="false"
              errors={List.wrap(@errors[account.domain])}
            />
            <div id={"github-#{account.domain}-state"} class="text-meta">
              <%= cond do %>
                <% account.login == nil -> %>
                  <.lamp kind="quiet" variant={:text}>No account, so no pull requests here</.lamp>
                <% @signed_in == nil -> %>
                  <.lamp kind="quiet" variant={:text}>Checking {account.login}</.lamp>
                <% account.signed_in -> %>
                  <.lamp kind="live" variant={:text}>{account.login} is signed in</.lamp>
                <% true -> %>
                  <.lamp kind="turn" variant={:text}>{account.login} is not signed in here</.lamp>
              <% end %>
            </div>
          </div>

          <section
            :if={@sign_in?}
            id="github-sign-in"
            class="grid grid-cols-1 gap-2 rounded-lg border border-line bg-well p-3"
          >
            <h3 class="text-body-sm font-semibold text-ink">Sign in to GitHub</h3>
            <p class="text-meta text-graphite">
              Run this in a terminal on this machine and pick the account in the browser. It keeps the accounts you have.
            </p>
            <code id="github-sign-in-command" class="font-mono text-meta wrap-anywhere text-ink">
              gh auth login --web
            </code>
            <div class="flex flex-wrap gap-2">
              <.button
                id="github-sign-in-copy"
                type="button"
                intent={:secondary}
                size="sm"
                data-copy="gh auth login --web"
              >
                <.icon name="hero-document-duplicate-micro" class="size-3.5" />
                <span data-copy-label>Copy</span>
              </.button>
              <.button
                id="github-check"
                type="button"
                intent={:secondary}
                size="sm"
                phx-click="check"
                phx-target={@myself}
              >
                Check again
              </.button>
            </div>
          </section>

          <.button
            id="github-save"
            type="submit"
            intent={:primary}
            class="justify-self-end"
            phx-disable-with="Saving"
          >
            Save
          </.button>
        </.form>
      </.sheet>
    </div>
    """
  end

  defp domain_label(:work), do: "Work"
  defp domain_label(:personal), do: "Personal"
end
