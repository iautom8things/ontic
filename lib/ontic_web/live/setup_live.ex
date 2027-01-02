defmodule OnticWeb.SetupLive do
  @moduledoc """
  First-run owner claim page at `/setup`, outside the shell and strictly on
  local loopback (ontic.access.req.loopback_owner_claim).

  Renders only while Ontic has no owner. Validates the setup code, email, and
  password locally, then triggers a plain HTTP POST to `SetupController` so
  ownership is claimed atomically and the 60-day session cookie is set in one
  step. Never places a setup code in socket assigns, rendered HTML values,
  URLs, logs, or flash.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [brand: 1]

  alias Ontic.Accounts
  alias Ontic.Accounts.SetupClaim
  alias Ontic.Instances
  alias Ontic.Safety.Presets
  alias OnticWeb.{SafetyWords, ShellComponents}

  @email_regex ~r/^[^@,;\s]+@[^@,;\s]+$/

  @doc "Plain human error message shared by SetupLive and SetupController."
  @spec message(atom() | {:invalid_code, non_neg_integer()}) :: String.t()
  def message(:empty_code), do: "Enter the setup code from your terminal."

  def message(:no_active_claim),
    do: "No setup code is active. Run #{Instances.setup_command()} on this machine to print one."

  def message(:claim_expired),
    do:
      "That setup code expired. Run #{Instances.setup_command()} on this machine to print a fresh one."

  def message(:too_many_attempts),
    do:
      "Too many wrong setup codes. Run #{Instances.setup_command()} on this machine to print a fresh one."

  def message(:password_mismatch), do: "Passwords do not match."
  def message(:unknown_preset), do: "Pick Standard or Locked."

  def message({:invalid_code, 1}),
    do: "That setup code did not match. 1 try left before it locks."

  def message({:invalid_code, remaining}),
    do: "That setup code did not match. #{remaining} tries left before it locks."

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    status = Accounts.setup_claim_status()

    {:ok,
     socket
     |> assign(:page_title, "Claim ownership")
     |> assign(:instance, ShellComponents.instance_name())
     |> assign(:claim_status, status)
     |> assign(:error, Phoenix.Flash.get(socket.assigns.flash, :error))
     |> assign(:claiming, false)
     |> assign(:preset, preset(Phoenix.Flash.get(socket.assigns.flash, :preset)))
     |> assign(:form, to_form(%{"email" => ""}, as: "setup"))}
  end

  # What was picked when the claim was refused, or the first one.
  defp preset(refused) do
    Enum.find(Presets.first_run(), hd(Presets.first_run()), &(to_string(&1) == refused))
  end

  @impl Phoenix.LiveView
  def handle_event("submit", %{"setup" => params}, socket) when is_map(params) do
    code = string_param(params, "code")
    email = params |> string_param("email") |> String.trim()
    password = string_param(params, "password")
    confirmation = string_param(params, "password_confirmation")

    case validate_submission(code, email, password, confirmation) do
      :ok ->
        # Never store the raw setup code or password in socket assigns or HTML.
        {:noreply,
         socket
         |> assign(:error, nil)
         |> assign(:claiming, true)
         |> assign(:form, to_form(%{"email" => email}, as: "setup"))}

      {:error, message} ->
        {:noreply,
         socket
         |> assign(:error, message)
         |> assign(:claiming, false)
         |> assign(:form, to_form(%{"email" => email}, as: "setup"))}
    end
  end

  def handle_event("submit", _params, socket) do
    {:noreply, assign(socket, error: message(:empty_code), claiming: false)}
  end

  defp string_param(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) -> value
      _ -> ""
    end
  end

  defp validate_submission(code, email, password, confirmation) do
    cond do
      SetupClaim.normalize_code(code) == "" ->
        {:error, message(:empty_code)}

      email == "" or not Regex.match?(@email_regex, email) or String.length(email) > 160 ->
        {:error, "Enter a valid email address."}

      byte_size(password) < 12 ->
        {:error, "Password must be at least 12 characters."}

      byte_size(password) > 72 ->
        {:error, "Password must be at most 72 bytes."}

      password != confirmation ->
        {:error, message(:password_mismatch)}

      true ->
        :ok
    end
  end

  defp status_notice(:none, nil), do: message(:no_active_claim)
  defp status_notice(:expired, nil), do: message(:claim_expired)

  defp status_notice(:exhausted, nil),
    do:
      "The last setup code locked after too many wrong tries. Run #{Instances.setup_command()} on this machine to print a fresh one."

  defp status_notice(_, _), do: nil

  @impl Phoenix.LiveView
  def render(assigns) do
    assigns = assign(assigns, :notice, status_notice(assigns.claim_status, assigns.error))

    ~H"""
    <main
      id="setup"
      class="flex min-h-dvh justify-center bg-canvas px-4 pt-14 pb-9 text-ink desk:px-5 desk:pt-24 desk:pb-12"
    >
      <div class="w-full max-w-86">
        <header class="mb-7 flex flex-col items-center gap-1 text-center">
          <span class="mb-2"><.brand size="lg" /></span>
          <h1 class="text-title font-bold tracking-tight">Claim Ontic</h1>
          <p id="setup-instance" class="text-body-sm text-graphite">{@instance}</p>
        </header>

        <p
          :if={@notice}
          id="setup-status-notice"
          class="mb-3 flex items-start gap-2 rounded-lg bg-well px-3 py-2.5 text-body-sm leading-meta text-ink-2"
        >
          <.icon name="hero-information-circle-micro" class="mt-0.5 size-4 shrink-0 text-icon" />
          <span>{@notice}</span>
        </p>

        <.form
          for={@form}
          id="setup-form"
          action={~p"/setup"}
          method="post"
          phx-submit="submit"
          phx-trigger-action={@claiming}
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
              <span class="w-20 shrink-0 text-body-sm font-semibold text-graphite">Code</span>
              <input
                id="setup-code"
                type="text"
                name="setup[code]"
                autocomplete="one-time-code"
                autocapitalize="characters"
                spellcheck="false"
                autofocus
                placeholder="XXXXX-XXXXX-XXXXX-XXXXX"
                aria-describedby="setup-message"
                aria-invalid={@error && "true"}
                class="min-w-0 flex-1 border-0 bg-transparent p-0 font-mono text-body text-ink outline-none placeholder:text-graphite"
              />
            </label>
            <label class="flex h-14 items-center gap-3 border-b border-line px-3.5">
              <span class="w-20 shrink-0 text-body-sm font-semibold text-graphite">Email</span>
              <input
                id="setup-email"
                type="email"
                name={@form[:email].name}
                value={@form[:email].value}
                autocomplete="username"
                placeholder="you@example.com"
                aria-describedby="setup-message"
                aria-invalid={@error && "true"}
                class="min-w-0 flex-1 border-0 bg-transparent p-0 text-body text-ink outline-none placeholder:text-graphite"
              />
            </label>
            <label class="flex h-14 items-center gap-3 border-b border-line px-3.5">
              <span class="w-20 shrink-0 text-body-sm font-semibold text-graphite">Password</span>
              <input
                id="setup-password"
                type="password"
                name="setup[password]"
                autocomplete="new-password"
                placeholder="12 to 72 characters"
                aria-describedby="setup-message"
                aria-invalid={@error && "true"}
                class="min-w-0 flex-1 border-0 bg-transparent p-0 text-body text-ink outline-none placeholder:text-graphite"
              />
            </label>
            <label class="flex h-14 items-center gap-3 px-3.5">
              <span class="w-20 shrink-0 text-body-sm font-semibold text-graphite">Confirm</span>
              <input
                id="setup-password-confirmation"
                type="password"
                name="setup[password_confirmation]"
                autocomplete="new-password"
                placeholder="Repeat password"
                aria-describedby="setup-message"
                aria-invalid={@error && "true"}
                class="min-w-0 flex-1 border-0 bg-transparent p-0 text-body text-ink outline-none placeholder:text-graphite"
              />
            </label>
          </div>

          <p
            id="setup-message"
            aria-live="polite"
            class={[
              "mx-1 mt-2.5 mb-4 flex min-h-6 items-start gap-2 text-body-sm leading-meta",
              if(@error, do: "text-stuck-ink", else: "text-graphite")
            ]}
          >
            <%= if @error do %>
              <.icon name="hero-exclamation-circle-micro" class="mt-0.5 size-4 shrink-0" />
              <span id="setup-error">{@error}</span>
            <% else %>
              <span>
                Enter the single-use setup code from your terminal. It expires in 10 minutes.
              </span>
            <% end %>
          </p>

          <%!-- The browser keeps the pick, so no update from here sets it back. --%>
          <.radio_list
            id="setup-presets"
            legend="How agents work on this computer"
            phx-update="ignore"
          >
            <.radio_card
              :for={name <- Presets.first_run()}
              id={"setup-preset-#{name}"}
              name="setup[preset]"
              value={to_string(name)}
              label={SafetyWords.preset(name)}
              description={SafetyWords.first_run(name)}
              checked={name == @preset}
              in_list
            />
          </.radio_list>
          <p class="mx-1 mt-2 mb-5 text-meta text-graphite">
            You can change this at any time in Settings, Safety.
          </p>

          <.button
            id="setup-submit"
            intent={:primary}
            type="submit"
            disabled={@claiming}
            phx-disable-with="Claiming"
            size="lg"
            class="w-full"
          >
            {if @claiming, do: "Claiming", else: "Claim ownership"}
          </.button>
        </.form>
      </div>
    </main>
    """
  end
end
