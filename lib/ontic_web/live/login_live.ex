defmodule OnticWeb.LoginLive do
  @moduledoc """
  The sign-in page at /login, outside the shell (ontic.access.req.sign_in_states).

  One field group with the owner's email read only, there for password
  managers, and the password; one Sign in button; the 60-day line. An empty
  password is refused here and never posts. A filled one posts the form to
  UserSessionController, which sets the session cookie, and a wrong password
  comes back as a flash. A followed link that needed sign-in shows above the
  form, and sign-in lands on it; a bare "/" shows none. The form has no
  phx-change, so a retry never wipes what the browser filled in.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [brand: 1]

  alias Ontic.Accounts
  alias OnticWeb.ShellComponents

  @messages %{
    empty_password: "Enter your password.",
    wrong_password: "Wrong password. Check your password manager or reset it from this machine."
  }

  @doc "The line the form shows for an empty or wrong password."
  @spec message(:empty_password | :wrong_password) :: String.t()
  def message(reason), do: Map.fetch!(@messages, reason)

  @impl Phoenix.LiveView
  def mount(_params, session, socket) do
    email = with %Accounts.User{email: email} <- Accounts.owner(), do: email

    {:ok,
     socket
     |> assign(:page_title, "Sign in")
     |> assign(:instance, ShellComponents.instance_name())
     |> assign(:owner_email, email)
     |> assign(:return_to, session["user_return_to"])
     |> assign(:error, Phoenix.Flash.get(socket.assigns.flash, :error))
     |> assign(:signing_in, false)
     |> assign(:preview?, Ontic.Env.get(:preview, false))
     |> assign(:form, to_form(%{"email" => email}, as: "user"))}
  end

  @impl Phoenix.LiveView
  def handle_event("submit", %{"user" => %{"password" => password}}, socket)
      when is_binary(password) and password != "" do
    {:noreply, assign(socket, error: nil, signing_in: true)}
  end

  def handle_event("submit", _params, socket) do
    {:noreply, assign(socket, :error, message(:empty_password))}
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <main
      id="login"
      class="flex min-h-dvh justify-center bg-canvas px-4 pt-14 pb-9 text-ink in-data-keyboard-open:pt-3 in-data-keyboard-open:pb-24 desk:px-5 desk:pt-24 desk:pb-12"
    >
      <div class="w-full max-w-86">
        <header class="mb-7 flex flex-col items-center gap-1 text-center in-data-keyboard-open:mb-3">
          <span class="mb-2 in-data-keyboard-open:mb-0"><.brand size="lg" /></span>
          <h1 class="text-title font-bold tracking-tight">Ontic</h1>
          <p id="login-instance" class="text-body-sm text-graphite">{@instance}</p>
        </header>

        <p
          :if={@owner_email == nil and not @preview?}
          id="login-no-owner"
          class="rounded-xl border border-line px-5 py-4 text-body-sm text-ink-2"
        >
          Ontic has no owner yet. On the computer running Ontic, run
          <span class="whitespace-nowrap">{Ontic.Instances.setup_command()}</span>
          and open the printed setup address there.
        </p>

        <div :if={@owner_email}>
          <p
            :if={@return_to && @return_to != "/"}
            id="login-return"
            class="mb-3 flex items-start gap-2 rounded-lg bg-well px-3 py-2.5 text-body-sm leading-meta text-ink-2"
          >
            <.icon name="hero-link-micro" class="mt-0.5 size-4 shrink-0 text-icon" />
            <span>
              Sign in to open the link you followed:
              <code class="font-mono text-caption break-all">{@return_to}</code>
            </span>
          </p>

          <.form
            for={@form}
            id="login-form"
            action={~p"/login"}
            method="post"
            phx-submit="submit"
            phx-trigger-action={@signing_in}
            novalidate
          >
            <div class={[
              "overflow-hidden rounded-xl border bg-raised transition-colors",
              if(@error,
                do: "border-stuck",
                else: "border-edge focus-within:border-focus"
              )
            ]}>
              <label class="flex h-14 items-center gap-3 border-b border-line px-3.5">
                <span class="w-20 shrink-0 text-body-sm font-semibold text-graphite">Owner</span>
                <input
                  id="login-email"
                  type="email"
                  name={@form[:email].name}
                  value={@form[:email].value}
                  autocomplete="username"
                  readonly
                  class="min-w-0 flex-1 truncate border-0 bg-transparent p-0 text-body text-ink-2 outline-none"
                />
              </label>
              <label class="flex h-14 items-center gap-3 px-3.5">
                <span class="w-20 shrink-0 text-body-sm font-semibold text-graphite">Password</span>
                <input
                  id="login-password"
                  type="password"
                  name={@form[:password].name}
                  autocomplete="current-password"
                  autofocus
                  aria-describedby="login-message"
                  aria-invalid={@error && "true"}
                  class="min-w-0 flex-1 border-0 bg-transparent p-0 text-body text-ink outline-none"
                />
              </label>
            </div>

            <p
              id="login-message"
              aria-live="polite"
              class={[
                "mx-1 mt-2.5 mb-4 flex min-h-6 items-start gap-2 text-body-sm leading-meta",
                if(@error, do: "text-stuck-ink", else: "text-graphite")
              ]}
            >
              <%= if @error do %>
                <.icon name="hero-exclamation-circle-micro" class="mt-0.5 size-4 shrink-0" />
                <span id="login-error">{@error}</span>
              <% else %>
                <span>You stay signed in on this device for 60 days.</span>
              <% end %>
            </p>

            <.button
              id="login-submit"
              intent={:primary}
              type="submit"
              disabled={@signing_in}
              phx-disable-with="Signing in"
              size="lg"
              class="w-full"
            >
              {if @signing_in, do: "Signing in", else: "Sign in"}
            </.button>
          </.form>
        </div>
        <%!-- bin/preview only: its data is empty and nobody else reaches it. --%>
        <.button
          :if={@preview?}
          id="login-preview"
          href="/dev/sign-in"
          size="lg"
          class="mt-3 w-full"
        >
          Sign in to this preview
        </.button>
      </div>
    </main>
    """
  end
end
