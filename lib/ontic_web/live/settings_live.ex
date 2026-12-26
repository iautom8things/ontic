defmodule OnticWeb.SettingsLive do
  @moduledoc """
  /settings (ontic.web.shell.req.settings_page): the page every setting is
  reached from. It opens on Preferences, the same group the rail's popover
  and the phone's More sheet hold (`OnticWeb.Preferences`), beside the side
  nav that gathers the other settings pages
  (`OnticWeb.ShellComponents.settings_page/1`). Where the nav has no room,
  the pages follow Preferences as a list.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page_head: 1, settings_list: 1, settings_page: 1]

  alias Ontic.Settings
  alias Ontic.Settings.Schema
  alias Ontic.Watches.Governance

  @groups [
    {"concurrency", "Concurrency",
     [
       {:helper_cap, "Helpers per session before a note in the log"},
       {:helper_max, "Most helpers per session"},
       {:council_max, "Most members in a council"},
       {:thread_open_cap, "Threads opened per session"},
       {:worker_cap, "Workers running at once"}
     ]},
    {"automation", "Automation",
     [
       {:watch_per_target_cap, "Watches per chat, thread or worker"},
       {:watch_daily_cap, "Watch wakes a day per chat, thread or worker"},
       {:house_daily_cap, "House model runs per day"}
     ]},
    {"storage", "Sessions & Storage",
     [
       {:session_idle_minutes, "End idle sessions after (minutes)"},
       {:session_hang_minutes, "Stop unresponsive turns after (minutes)"},
       {:outbox_max_queued, "Queued messages per machine"}
     ]}
  ]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> limits_form()
     |> assign(
       zone_form: to_form(%{"zone" => Ontic.Stamp.preferences().choice || ""}),
       form_error: nil
     )}
  end

  @impl Phoenix.LiveView
  def handle_event("set_zone", %{"zone" => input}, socket) when is_binary(input) do
    zone = String.trim(input)

    if zone == "" or Ontic.Stamp.zone(zone) != nil do
      {:noreply, socket |> assign(form_error: nil) |> push_event("display-zone", %{zone: zone})}
    else
      {:noreply, assign(socket, form_error: "Choose a valid IANA time zone.")}
    end
  end

  def handle_event("set_limits", %{"limits" => inputs}, socket) when is_map(inputs) do
    changes =
      for {key, _} <- Schema.limits(),
          value <- [parse_limit(inputs[key])],
          value != socket.assigns.limit_values[key],
          into: %{},
          do: {key, value}

    case Settings.put_limits(:owner, changes, socket.assigns.settings_version) do
      {:ok, _} ->
        {:noreply, socket |> limits_form() |> put_flash(:info, "Saved the limits.")}

      {:error, {:stale, _}} ->
        {:noreply,
         socket
         |> limits_form()
         |> assign(limit_error: "Settings changed. Check the current limits and try again.")}

      _ ->
        {:noreply, assign(socket, limit_error: "Enter whole numbers within the limits shown.")}
    end
  end

  # A limit's range in words, never its raw integer bounds: "Up to 500",
  # or "1 or more" where only a machine caps it: Postgres's integer, or the
  # longest timer Erlang sets, in minutes.
  @machine_bounds [2_147_483_647, div(4_294_967_295, 60_000)]

  defp range_words(0.._//_), do: "0 is no limit"
  defp range_words(first..last//_) when last in @machine_bounds, do: "#{first} or more"
  defp range_words(_first..last//_), do: "Up to #{bound(last)}"

  defp bound(value), do: String.replace(Integer.to_string(value), ~r/\B(?=(\d{3})+$)/, ",")

  defp parse_limit(input) when is_binary(input) do
    case Integer.parse(input) do
      {value, ""} -> value
      _ -> nil
    end
  end

  defp parse_limit(_), do: nil

  defp limits_form(socket) do
    head = Settings.current(:workspace)
    saved = if head, do: Settings.Revision.public_values(head), else: %{}

    values =
      Map.new(Schema.limits(), fn {key, _range} ->
        {key, saved[key] || Settings.default_limit(String.to_existing_atom(key))}
      end)

    assign(socket,
      groups: @groups,
      limit_values: values,
      most_wakes_today: Governance.most_wakes_today(),
      limit_form: to_form(values, as: :limits),
      settings_version: (head && head.version) || 0,
      limit_error: nil
    )
  end

  @impl Phoenix.LiveView
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chief_pick={@chief_pick}
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.settings_page id="settings-page" active={@nav_active}>
        <.page_head title="Settings" />
        <div class="grid max-w-(--o-layout-object) gap-5">
          <%!-- On the phone the groups sit on the canvas under their
               headings, over a hairline, not in cards (docs/design/STYLE.md,
               Phone rows). --%>
          <section
            aria-labelledby="preferences-h"
            class="grid gap-5 rounded-xl border border-line bg-raised p-4 desk:p-5 max-desk:rounded-none max-desk:border-x-0 max-desk:border-t-0 max-desk:bg-transparent max-desk:px-0 max-desk:pt-0 max-desk:pb-6"
          >
            <div class="grid gap-0.5">
              <h2 id="preferences-h" class="text-body font-semibold text-ink">Preferences</h2>
              <p class="text-meta text-graphite">
                The look shows on every device. The rest stay on this one.
              </p>
            </div>
            <.live_component
              module={OnticWeb.Preferences}
              id="settings-preferences"
              prefix="settings-"
              look_version={@look.version}
            />
            <.form id="display-zone" for={@zone_form} phx-submit="set_zone" phx-hook=".DisplayZone">
              <.input
                field={@zone_form[:zone]}
                label="Display time zone"
                placeholder="Use browser time zone"
                maxlength="100"
              />
              <p class="text-meta text-graphite">
                Enter a zone such as Europe/Paris, or leave blank to follow this browser. Schedules keep this machine’s time.
              </p>
              <p :if={@form_error} role="alert" class="text-meta text-stuck-ink">
                {@form_error}
              </p>
              <.button
                id="save-zone"
                type="submit"
                intent={:secondary}
                size="sm"
                class="mt-2"
                phx-disable-with="Saving"
              >
                Save time zone
              </.button>
            </.form>
            <script :type={Phoenix.LiveView.ColocatedHook} name=".DisplayZone">
              export default {
                mounted() {
                  this.handleEvent("display-zone", ({zone}) => {
                    localStorage.setItem("ontic-zone", zone)
                    location.reload()
                  })
                }
              }
            </script>
          </section>
          <section class="grid gap-2 rounded-xl border border-line bg-raised p-4 desk:p-5 max-desk:rounded-none max-desk:border-x-0 max-desk:border-t-0 max-desk:bg-transparent max-desk:px-0 max-desk:pt-0 max-desk:pb-6">
            <h2 class="text-body font-semibold text-ink">Limits</h2>
            <p class="text-meta text-graphite">
              Past its opened threads or watches, a session goes on and Ontic notes it in the log.
              An agent can't start more than the most helpers or council members, and
              council members count as helpers. Extra workers wait in the queue.
            </p>
            <.form id="limits" for={@limit_form} phx-submit="set_limits" class="grid gap-4">
              <fieldset
                :for={{id, title, fields} <- @groups}
                id={"limits-#{id}"}
                class="min-w-0 border-t border-line"
              >
                <legend class="py-3 pr-2 text-meta font-semibold text-ink">{title}</legend>
                <div class="grid gap-3 sm:grid-cols-2">
                  <%= for {key, label} <- fields do %>
                    <% range = Map.fetch!(Schema.limits(), Atom.to_string(key)) %>
                    <div class="min-w-0">
                      <.input
                        field={@limit_form[key]}
                        label={label}
                        type="number"
                        min={range.first}
                        max={range.last}
                        aria-describedby={"range-#{key}"}
                        required
                      />
                      <p id={"range-#{key}"} class="text-meta text-graphite">
                        {range_words(range)}<span
                          :if={key == :watch_daily_cap}
                          id="wakes-today"
                        >. Most today: {@most_wakes_today}</span>
                      </p>
                    </div>
                  <% end %>
                </div>
              </fieldset>
              <div :if={@limit_error} role="alert">
                <.field_error>{@limit_error}</.field_error>
              </div>
              <.button
                id="save-limits"
                type="submit"
                intent={:secondary}
                size="sm"
                class="justify-self-start"
                phx-disable-with="Saving"
              >
                Save limits
              </.button>
            </.form>
          </section>
          <section class="grid gap-2 rounded-xl border border-line bg-raised p-4 desk:p-5 max-desk:rounded-none max-desk:border-x-0 max-desk:border-t-0 max-desk:bg-transparent max-desk:px-0 max-desk:pt-0 max-desk:pb-6">
            <h2 class="text-body font-semibold text-ink">Local MCP servers</h2>
            <p class="text-meta text-graphite">
              Check approved servers by domain, then choose which reads an agent can use.
            </p>
            <div class="flex flex-wrap gap-2">
              <.button id="settings-servers" navigate={~p"/domains"} intent={:secondary} size="sm">
                View domains
              </.button>
              <.button id="settings-agents" navigate={~p"/agents"} intent={:tertiary} size="sm">
                Edit agents
              </.button>
            </div>
          </section>
          <.settings_list />
          <.link
            navigate={~p"/updates"}
            id="settings-version"
            class="flex min-h-(--o-hit) flex-wrap items-center gap-x-2 text-meta text-graphite hover:text-ink"
          >
            <% build = Ontic.Updates.current() %> Ontic {build.version} · {build.sha} · {build.mode}
            <span :if={build.built_at}>Built {Ontic.Stamp.stamp(build.built_at)}</span>
          </.link>
        </div>
      </.settings_page>
    </Layouts.app>
    """
  end
end
