defmodule OnticWeb.InstancesLive.GithubSheet do
  @moduledoc """
  The sheet that says which GitHub account reads each domain's repos
  (ontic.platform.github_accounts), of this machine or, with `machine`, of a linked one. It tells
  the page `{:github_accounts, :saved | :closed}`.

  An account gh is not signed in to is saved all the same. Then the sheet starts the sign-in there
  and shows its link and its code (ontic.platform.sign_ins). It goes on without the sheet, and a
  sheet that opens again shows where it stands.
  """
  use OnticWeb, :live_component

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.Stamp
  alias OnticWeb.LinkedGithub

  @look_ms to_timeout(second: 2)

  @impl Phoenix.LiveComponent
  def update(_assigns, %{assigns: %{github: _open}} = socket), do: {:ok, socket}

  def update(assigns, socket) do
    socket =
      assign(socket,
        machine: assigns[:machine],
        github: nil,
        form: %{},
        errors: %{},
        signed_in: nil,
        busy?: false
      )

    case assigns[:github] || LinkedGithub.ask(nil, %{"set" => "look"}) do
      {:ok, github} -> {:ok, open(socket, github)}
      %{accounts: _} = github -> {:ok, open(socket, github)}
    end
  end

  defp open(socket, github) do
    form = Map.new(github.accounts, &{to_string(&1.domain), &1.saved || ""})
    socket |> assign(form: form) |> show(github) |> check()
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", %{"github" => params}, socket),
    do: {:noreply, socket |> assign(errors: %{}) |> update(:form, &merge(&1, params))}

  def handle_event("save", %{"github" => params}, %{assigns: %{busy?: false}} = socket) do
    form = merge(socket.assigns.form, params)
    was = Map.new(socket.assigns.github.accounts, &{to_string(&1.domain), &1.saved})
    socket = assign(socket, form: form)
    {:noreply, tap(socket, :save, %{"set" => "save", "accounts" => form, "was" => was})}
  end

  def handle_event("check", _params, socket), do: {:noreply, check(socket)}

  def handle_event("sign-in", _params, %{assigns: %{busy?: false}} = socket),
    do: {:noreply, tap(socket, :sign_in, %{"set" => "sign_in"})}

  def handle_event("cancel-sign-in", %{"id" => id}, %{assigns: %{busy?: false}} = socket),
    do: {:noreply, tap(socket, :cancel, %{"set" => "cancel", "id" => id})}

  def handle_event("close", _params, socket) do
    send(self(), {:github_accounts, :closed})
    {:noreply, socket}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # One tap goes out at a time, and none twice.
  defp tap(%{assigns: %{machine: machine}} = socket, name, params) do
    socket
    |> assign(busy?: true, errors: %{})
    |> start_async(name, fn -> LinkedGithub.ask(machine, params) end)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:check, {:ok, {:ok, signed_in}}, socket),
    do: {:noreply, assign(socket, signed_in: signed_in)}

  def handle_async(:check, _failed, socket), do: {:noreply, assign(socket, signed_in: %{})}

  def handle_async(:watch, {:ok, {:ok, github}}, socket) do
    socket = show(socket, github)
    # Now gh knows one more account.
    {:noreply, if(state(socket) == :done, do: check(socket), else: socket)}
  end

  # The sign-in goes on there, so a miss is asked again.
  def handle_async(:watch, _failed, socket), do: {:noreply, watch(socket)}

  def handle_async(name, {:ok, {:ok, github}}, socket) do
    socket = socket |> assign(busy?: false) |> show(github)

    if name == :save do
      send(self(), {:github_accounts, :saved})
      {:noreply, check(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(_tap, {:ok, {:error, errors}}, socket),
    do: {:noreply, assign(socket, busy?: false, errors: errors)}

  def handle_async(_tap, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy?: false, errors: %{base: "That went wrong. Try again."})}

  # One that ended a while ago says nothing about now.
  defp show(socket, %{sign_in: %{state: state, ends_at: ends_at}} = github)
       when state in [:done, :failed] do
    old? = ends_at == nil or DateTime.compare(ends_at, DateTime.utc_now()) == :lt
    assign(socket, github: if(old?, do: %{github | sign_in: nil}, else: github))
  end

  defp show(socket, github), do: socket |> assign(github: github) |> watch()

  defp watch(%{assigns: %{machine: machine, github: %{sign_in: %{state: state}}}} = socket)
       when state in [:starting, :open] do
    start_async(socket, :watch, fn ->
      Process.sleep(@look_ms)
      LinkedGithub.ask(machine, %{"set" => "look"})
    end)
  end

  defp watch(socket), do: socket

  defp state(%{assigns: %{github: %{sign_in: %{state: state}}}}), do: state
  defp state(_socket), do: nil

  # Asks gh about the accounts in use, not the ones being typed.
  defp check(%{assigns: %{machine: machine}} = socket) do
    socket
    |> assign(signed_in: nil)
    |> start_async(:check, fn -> LinkedGithub.ask(machine, %{"set" => "check"}) end)
  end

  defp merge(form, params) do
    typed = for {domain, _} <- form, is_binary(params[domain]), do: {domain, params[domain]}
    Map.merge(form, Map.new(typed))
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    accounts =
      for account <- assigns.github.accounts do
        signed_in =
          account.login && assigns.signed_in && Map.get(assigns.signed_in, account.login)

        Map.put(account, :signed_in, signed_in)
      end

    assigns =
      assign(assigns,
        accounts: accounts,
        where: assigns.machine || if(OnticWeb.Paths.framed?(), do: Ontic.Instances.name()),
        sign_in: assigns.github.sign_in,
        sign_in?: assigns.github.sign_in != nil or Enum.any?(accounts, &(&1.signed_in == false))
      )

    ~H"""
    <div>
      <.sheet
        id="github-sheet"
        desk={:drawer}
        close={JS.push("close", target: @myself)}
        pad={false}
        class="max-desk:max-h-sheet"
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
              GitHub accounts{if @where, do: " on " <> @where}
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

          <div :if={@errors[:base]} id="github-error" role="alert">
            <.field_error>{@errors[:base]}</.field_error>
          </div>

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
                  <.lamp kind="quiet" variant={:text}>No account, so no pull requests</.lamp>
                <% @signed_in == nil -> %>
                  <.lamp kind="quiet" variant={:text}>Checking {account.login}</.lamp>
                <% account.signed_in -> %>
                  <.lamp kind="live" variant={:text}>{account.login} is signed in</.lamp>
                <% true -> %>
                  <.lamp kind="turn" variant={:text}>{account.login} is not signed in</.lamp>
              <% end %>
            </div>
          </div>

          <section
            :if={@sign_in?}
            id="github-sign-in"
            aria-live="polite"
            class="grid grid-cols-1 gap-2 rounded-lg border border-line bg-well p-3"
          >
            <h3 class="text-body-sm font-semibold text-ink">
              Sign in to GitHub{if @where, do: " on " <> @where}
            </h3>
            <%= case @sign_in do %>
              <% %{state: :starting} -> %>
                <p class="flex items-center gap-2 text-meta text-graphite">
                  <.spinner size="sm" /> Getting a code from GitHub
                </p>
              <% %{state: :open} -> %>
                <p class="text-meta text-graphite">
                  Open GitHub, sign in to the account you want and type this code there. It works until {Stamp.clock(
                    @sign_in.ends_at
                  )}.
                </p>
                <div class="flex flex-wrap items-center gap-2">
                  <code id="github-code" class="font-mono text-title font-semibold text-ink">
                    {@sign_in.code}
                  </code>
                  <.button
                    id="github-code-copy"
                    type="button"
                    intent={:secondary}
                    size="sm"
                    data-copy={@sign_in.code}
                  >
                    <.icon name="hero-document-duplicate-micro" class="size-3.5" />
                    <span data-copy-label>Copy</span>
                  </.button>
                </div>
              <% %{state: :done} -> %>
                <.lamp kind="live" variant={:text}>GitHub took the sign-in</.lamp>
                <.field_error :if={@sign_in.why}>{@sign_in.why}</.field_error>
              <% %{state: :failed} -> %>
                <.field_error>{@sign_in.why || "The sign-in did not work. Try again."}</.field_error>
              <% nil -> %>
                <p class="text-meta text-graphite">
                  You get a link and a code for your browser. The accounts gh has now stay, and agents keep the one they use now.
                </p>
            <% end %>
            <div class="flex flex-wrap gap-2">
              <.button
                :if={match?(%{state: :open}, @sign_in)}
                id="github-open"
                intent={:primary}
                size="sm"
                href={@sign_in.url}
                target="_blank"
                rel="noopener noreferrer"
              >
                Open GitHub <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" />
              </.button>
              <.button
                :if={match?(%{state: state} when state in [:starting, :open], @sign_in)}
                id="github-sign-in-cancel"
                type="button"
                intent={:tertiary}
                size="sm"
                phx-click="cancel-sign-in"
                phx-value-id={@sign_in.id}
                phx-target={@myself}
                disabled={@busy?}
              >
                Cancel
              </.button>
              <.button
                :if={@sign_in == nil or @sign_in.state in [:done, :failed]}
                id="github-sign-in-start"
                type="button"
                intent={:secondary}
                size="sm"
                phx-click="sign-in"
                phx-target={@myself}
                disabled={@busy?}
              >
                {cond do
                  @sign_in == nil -> "Sign in"
                  @sign_in.state == :failed -> "Try again"
                  true -> "Sign in to another account"
                end}
              </.button>
            </div>
          </section>

          <.button
            id="github-save"
            type="submit"
            intent={:primary}
            class="justify-self-end"
            disabled={@busy?}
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
