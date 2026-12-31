defmodule OnticWeb.LookLive do
  @moduledoc """
  /look, as j-ontic draws it (ontic.look.req.look_page): the night looks
  first (ontic.look.req.presets), one card each with a preview in its own
  colors, which apply with one tap and Undo on the toast; then a
  specimen, every token group with live swatches and both theme values, the
  kind glyphs, the agent palette and the twelve silhouettes, and History
  with who, the ask and each version's diffs. Each token's use line comes
  from the seed, so the store's older wording never shows.

  History offers Undo on the newest version and Restore on older ones. A
  version a later vM changed reads "Replaced by vM" with Undo off, and reads
  "In effect" with Undo again once vM is undone. v1, the starting look,
  reads Replaced by vM while a later version's value stands, and In effect
  once the look is back at it. Undo and Restore draw on the locked safe
  tokens. "Ask the chief of staff" goes to that agent's chat, where look changes are
  asked for; day colors also have manual controls.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents,
    only: [page_head: 1, settings_page: 1, lamp: 1, this_machine: 1]

  alias Ontic.Look
  alias OnticWeb.Components.LookComponents
  alias OnticWeb.Glyphs

  @groups [
    %{
      id: "color",
      label: "Color"
    },
    %{
      id: "type",
      label: "Type"
    },
    %{
      id: "space",
      label: "Space and shape"
    },
    %{
      id: "motion",
      label: "Motion"
    },
    %{
      id: "kinds",
      label: "Kinds"
    },
    %{
      id: "agents",
      label: "Agent icons"
    }
  ]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket =
      assign(socket,
        chief: OnticWeb.AgentComponents.chief_pick(),
        chief?: match?(%{archived_at: nil}, Ontic.Agents.get("chief-of-staff")),
        loaded?: connected?(socket),
        value_query: ""
      )

    {:ok, if(socket.assigns.loaded?, do: load(socket), else: socket)}
  end

  @impl Phoenix.LiveView
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @doc "Called by the Look hook after a look_changed broadcast: reloads tokens and History."
  @spec look_changed(pos_integer(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def look_changed(_n, socket), do: load(socket)

  @doc """
  How a History entry reads: In effect while its values stand, or "Replaced
  by vM" once a later version changed one of them (`Ontic.Look.replaced_by/1`).
  """
  @spec status(pos_integer() | nil) :: String.t()
  def status(nil), do: "In effect"
  def status(m), do: "Replaced by v#{m}"

  defp load(socket) do
    {tokens, history} =
      Ontic.Repo.read_many([&Look.tokens/0, &Look.history/0])

    actors = Ontic.Agents.actors(for %{who: "agent:" <> id} <- history, do: id)

    assign(socket,
      day: Ontic.Look.Day.options(tokens),
      preset: Ontic.Look.Presets.active(tokens),
      tokens: tokens,
      history: history,
      newest: history |> List.first() |> then(&(&1 && &1.n)),
      actors: actors,
      replaced: Look.replaced_by(history, {:latest, tokens})
    )
  end

  defp groups(tokens, query) do
    needle = String.downcase(String.trim(query))

    tokens =
      Enum.filter(tokens, fn token ->
        [token.name, use_line(token), token.value, token.light, token.dark]
        |> Enum.any?(fn value -> value && String.contains?(String.downcase(value), needle) end)
      end)

    by_group = Enum.group_by(tokens, & &1.group)

    for group <- @groups, tokens = by_group[group.id] do
      subs =
        tokens
        |> Enum.chunk_by(& &1.sub)
        |> Enum.map(fn [first | _] = chunk -> {first.sub, chunk} end)

      Map.merge(group, %{count: length(tokens), subs: subs})
    end
  end

  @impl Phoenix.LiveView
  def handle_event("look-search-values", %{"query" => query}, socket),
    do: {:noreply, assign(socket, :value_query, query)}

  def handle_event("day_colors", %{"group" => group, "key" => key}, socket) do
    case Ontic.Look.Day.apply_choice(
           socket.assigns.tokens,
           group,
           key,
           socket.assigns.look.version
         ) do
      {:ok, %{version: version}} ->
        {:noreply, socket |> OnticWeb.Live.Look.applied(version) |> load()}

      {:error, :no_change} ->
        {:noreply, socket}

      {:error, :contrast} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "These colors would make the page hard to read. Choose another combination."
         )}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, Look.message(error))}
    end
  end

  def handle_event("undo", %{"n" => n}, socket) do
    n = String.to_integer(n)

    case Look.undo(n, socket.assigns.look.version, via: "look") do
      {:ok, %{version: version}} ->
        {:noreply,
         committed(socket, version.n, "Undid v#{n}. Undo v#{version.n} to bring it back.")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, Look.message(error, n))}
    end
  end

  def handle_event("restore", %{"n" => n}, socket) do
    n = String.to_integer(n)

    case Look.restore(n, socket.assigns.look.version, via: "look") do
      {:ok, %{version: version}} ->
        {:noreply,
         committed(socket, version.n, "#{restored(n)}. Undo v#{version.n} to reverse it.")}

      {:error, :no_change} ->
        {:noreply,
         put_flash(socket, :error, "The look already matches v#{n}, so nothing changed.")}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, Look.message(error, n))}
    end
  end

  defp restored(1), do: "Restored the starting look"
  defp restored(n), do: "Restored v#{n}"

  defp committed(socket, n, message) do
    socket |> OnticWeb.Live.Look.own(n) |> put_flash(:info, message) |> load()
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.settings_page id="look-page" active={@nav_active}>
        <.page_head crumbs={@crumbs} show_current_crumb={false}>
          <:actions>
            <.button :if={@chief?} id="look-ask" navigate={~p"/chat/chief-of-staff"}>
              <.icon name="hero-chat-bubble-left-mini" class="size-4" /> Ask the chief of staff
            </.button>
          </:actions>
        </.page_head>
        <.this_machine id="look-this-machine" />

        <p :if={!@loaded?} role="status" class="flex items-center gap-2 text-meta text-graphite">
          <.spinner size="md" /> Loading themes
        </p>
        <div :if={@loaded?} class="flex flex-col gap-6">
          <div class="min-w-0 flex-1">
            <section
              id="look-day-colors"
              class="mb-4 grid gap-3 border-line max-desk:border-b max-desk:pb-6 desk:rounded-xl desk:border desk:bg-raised desk:p-5 desk:shadow-hairline"
            >
              <div class="grid gap-1">
                <h2 class="text-lead font-semibold text-ink">Day look</h2>
                <p class="text-meta text-graphite">
                  Choose a preset or mix backgrounds and text. Night colors stay the same.
                </p>
              </div>
              <div :for={{group, choices} <- @day} class="grid gap-1.5">
                <% label =
                  %{"day" => "Preset", "paper" => "Backgrounds", "text" => "Text and edges"}[group] %>
                <h3 class="text-meta font-semibold text-graphite">{label}</h3>
                <.segmented
                  id={"look-#{group}"}
                  label={label}
                  size="sm"
                  wrap
                  class="w-fit max-w-full"
                  value={Enum.find_value(choices, &(&1.active && &1.key))}
                  options={Enum.map(choices, &%{value: &1.key, label: &1.label})}
                  name="key"
                  on_pick="day_colors"
                  phx-value-group={group}
                />
              </div>
            </section>
            <section
              id="look-night"
              aria-labelledby="look-night-head"
              class="mb-4 grid gap-3 border-line max-desk:border-b max-desk:pb-6 desk:rounded-xl desk:border desk:bg-raised desk:p-5 desk:shadow-hairline"
            >
              <div class="grid gap-1">
                <h2 id="look-night-head" class="text-lead font-semibold text-ink">Night look</h2>
                <p class="text-meta text-graphite">
                  Sets the dark theme's colors. Day colors stay the same.
                </p>
              </div>
              <LookComponents.night_cards id="night-cards" active={@preset} />
              <%!-- The way back from a look that went wrong, drawn only from
                   the seed's own colors (ontic.look.req.default_look_recovery). --%>
              <a
                id="look-default-link"
                href={@current_path <> "?look=default"}
                class="flex min-h-(--o-hit) items-center gap-2.5 justify-self-start rounded-lg border border-safe-ink bg-safe-canvas px-3 text-meta font-semibold text-safe-ink desk:min-h-(--o-control-sm)"
              >
                <.icon name="hero-swatch-mini" class="size-4" /> Open this page in the starting look
              </a>
            </section>
            <.specimen chief={@chief} />

            <section class="rounded-xl border border-line bg-raised p-4">
              <.disclosure_button
                id="look-every-value"
                controls="look-values"
                show="Every value"
                hide="Hide values"
                class="justify-start"
              />
              <div id="look-values" class="hidden">
                <.form
                  for={to_form(%{"query" => @value_query}, as: nil)}
                  id="look-value-search"
                  phx-change="look-search-values"
                  class="max-w-sm py-3"
                >
                  <.input
                    id="look-value-query"
                    name="query"
                    type="search"
                    value={@value_query}
                    placeholder="Search values"
                    aria-label="Search values"
                    phx-debounce="150"
                  />
                </.form>
                <% groups = groups(@tokens, @value_query) %>
                <.empty_state :if={groups == []} id="look-no-values" icon="hero-magnifying-glass">
                  No values match your search.
                </.empty_state>
                <section
                  :for={group <- groups}
                  id={"group-" <> group.id}
                  class="border-t border-line py-3"
                >
                  <h2 class="text-body font-semibold">{group.label}</h2>
                  <.token_table subs={group.subs} />
                  <.agent_section :if={group.id == "agents" && @value_query == ""} chief={@chief} />
                </section>
              </div>
            </section>
          </div>

          <aside
            id="look-history"
            aria-label="History"
            class="scroll-mt-16"
          >
            <section class="border-line pb-3 max-desk:border-t max-desk:pt-4 desk:rounded-xl desk:border desk:bg-raised desk:px-5 desk:pt-4.5 desk:shadow-hairline">
              <h2 class="mb-2 text-lead font-semibold text-ink">History</h2>
              <ol>
                <.version
                  :for={version <- @history}
                  version={version}
                  newest={@newest}
                  actor={actor(version.who, @actors)}
                  replaced_by={@replaced[version.n]}
                />
              </ol>
            </section>
          </aside>
        </div>
      </.settings_page>
    </Layouts.app>
    """
  end

  attr :chief, :map, required: true

  defp specimen(assigns) do
    ~H"""
    <section
      id="look-specimen"
      aria-label="Live preview"
      class="mb-4 grid gap-5 rounded-xl border border-line bg-raised p-5 shadow-hairline xl:grid-cols-2"
    >
      <div class="flex gap-3 rounded-lg bg-canvas p-4 inset-ring inset-ring-line">
        <.agent_mark mark={@chief} size={32} />
        <div class="min-w-0 flex-1">
          <p class="flex items-baseline gap-2">
            <b class="text-body-sm font-semibold">Chief of staff</b>
            <time class="text-caption text-graphite tabular-nums">{Ontic.Stamp.wall("09:12")}</time>
          </p>
          <p class="mt-1 text-body text-ink">
            Here’s how this look reads in a thread.
          </p>
          <div
            aria-hidden="true"
            class="mt-3 overflow-hidden rounded-lg border border-line-strong bg-raised shadow-raise"
          >
            <div class="flex items-center justify-between gap-2 border-b border-line bg-tray px-3 py-2">
              <span class="flex items-center gap-2 text-meta font-semibold text-ink-2">
                <Glyphs.kind_glyph kind={:decision} /> Sign-off sample
              </span>
              <.lamp kind="turn">Your call</.lamp>
            </div>
            <div class="px-4 py-3">
              <p class="text-body font-semibold">A sign-off waits for you</p>
              <p class="text-body-sm text-graphite">Asked 4 minutes ago.</p>
            </div>
            <div id="look-sample-controls" inert class="flex justify-end gap-2 px-4 pb-3">
              <.button type="button" safe>Deny</.button>
              <.button type="button" intent={:irreversible}>Approve</.button>
            </div>
          </div>
        </div>
      </div>

      <div class="grid content-start gap-4">
        <div>
          <p class="mb-2 text-caption font-semibold text-graphite">Kinds</p>
          <ul id="look-kinds" class="flex flex-wrap gap-x-4 gap-y-3">
            <li
              :for={kind <- Glyphs.kinds()}
              class="grid justify-items-center gap-1 text-caption text-ink-2"
            >
              <Glyphs.kind_glyph kind={kind} class="size-6" />
              {Glyphs.kind(kind).name}
            </li>
          </ul>
        </div>
        <div>
          <p class="mb-2 text-caption font-semibold text-graphite">Surfaces, back to front</p>
          <div class="relative h-37.5">
            <span
              :for={{surface, i} <- Enum.with_index(~w(shelf canvas raised tray well))}
              class="absolute right-0 bottom-0 flex items-start rounded-md px-2 py-1.5 font-mono text-caption text-ink-2 inset-ring inset-ring-line-strong"
              style={"top: calc(var(--o-sp-5) * #{i}); left: calc(var(--o-sp-6) * #{i}); background: var(--o-#{surface})"}
            >
              --{surface}
            </span>
          </div>
        </div>
      </div>
    </section>
    """
  end

  attr :subs, :list, required: true

  defp token_table(assigns) do
    ~H"""
    <table class="mt-3 w-full border-collapse text-meta leading-meta">
      <thead class="max-desk:hidden">
        <tr class="text-left text-caption text-graphite">
          <th scope="col" class="py-1.5 pr-2 font-semibold">Preview</th>
          <th scope="col" class="py-1.5 pr-2 font-semibold">Token</th>
          <th scope="col" class="py-1.5 pr-2 font-semibold">Value</th>
        </tr>
      </thead>
      <tbody>
        <%= for {sub, tokens} <- @subs do %>
          <tr :if={sub}>
            <td colspan="3" class="pt-4 pb-1 text-caption font-semibold text-ink-2">{sub}</td>
          </tr>
          <tr
            :for={token <- tokens}
            id={"token-" <> token.name}
            class="border-t border-line max-desk:flex max-desk:flex-wrap max-desk:gap-x-3 max-desk:py-2"
          >
            <td class="w-14 py-2 pr-2 align-top max-desk:p-0"><.preview token={token} /></td>
            <td class="py-2 pr-2 align-top max-desk:min-w-0 max-desk:flex-1 max-desk:p-0">
              <code class="font-mono text-caption leading-caption break-all text-ink">
                --{token.name}
              </code>
              <span
                :if={Ontic.Look.Seed.safe?(token.name)}
                class="ml-1.5 rounded-xs bg-well px-1.5 py-0.5 text-caption font-semibold text-graphite"
              >
                Locked
              </span>
              <span class="mt-0.5 block text-caption leading-caption text-graphite">
                {use_line(token)}
              </span>
            </td>
            <td class="w-2/5 py-2 pr-2 align-top max-desk:w-full max-desk:p-0 max-desk:pl-17">
              <.values token={token} />
            </td>
          </tr>
        <% end %>
      </tbody>
    </table>
    """
  end

  attr :token, :map, required: true

  defp values(assigns) do
    ~H"""
    <span class="grid gap-0.5 font-mono text-caption leading-caption break-all text-ink-2">
      <%= if @token.value do %>
        <span><b class="font-sans font-semibold text-graphite">Both </b>{@token.value}</span>
      <% else %>
        <span><b class="font-sans font-semibold text-graphite">Day </b>{@token.light}</span>
        <span><b class="font-sans font-semibold text-graphite">Night </b>{@token.dark}</span>
      <% end %>
    </span>
    """
  end

  attr :token, :map, required: true

  defp preview(%{token: %{type: type, name: name}} = assigns) do
    assigns = assign(assigns, kind: preview_kind(type, name), var: "var(--o-#{name})")

    ~H"""
    <%= case @kind do %>
      <% :swatch -> %>
        <span class={[
          "relative inline-flex h-7 shrink-0 overflow-hidden rounded-sm bg-checker inset-ring inset-ring-line-strong",
          if(@token.value, do: "w-7", else: "w-12")
        ]}>
          <i class="flex-1" style={"background: " <> (@token.value || @token.light)}></i>
          <i :if={!@token.value} class="flex-1" style={"background: " <> @token.dark}></i>
        </span>
      <% :shadow -> %>
        <span class="inline-flex gap-1.5">
          <i
            class="size-5 rounded-xs bg-raised"
            style={"box-shadow: " <> (@token.value || @token.light)}
          >
          </i>
          <i
            :if={!@token.value}
            class="size-5 rounded-xs bg-raised"
            style={"box-shadow: " <> @token.dark}
          >
          </i>
        </span>
      <% :mix -> %>
        <span class="inline-flex h-7 w-7 overflow-hidden rounded-sm bg-checker inset-ring inset-ring-line-strong">
          <i
            class="flex-1"
            style={"background: color-mix(in srgb, var(--o-ink) #{@var}, transparent)"}
          >
          </i>
        </span>
      <% :font -> %>
        <span class="text-body-sm" style={"font-family: " <> @var}>Ag</span>
      <% :size -> %>
        <span class="leading-flat" style={"font-size: " <> @var}>Aa</span>
      <% :weight -> %>
        <span class="text-body-sm" style={"font-weight: " <> @var}>Aa</span>
      <% :tracking -> %>
        <span class="text-lead font-bold" style={"letter-spacing: " <> @var}>Aa</span>
      <% :width -> %>
        <span class="inline-block h-1.5 max-w-14 rounded-full bg-ink-2" style={"width: " <> @var}>
        </span>
      <% :height -> %>
        <span class="inline-block w-1.5 max-h-14 rounded-full bg-ink-2" style={"height: " <> @var}>
        </span>
      <% :line_height -> %>
        <span
          class="inline-block w-1.5 max-h-14 rounded-full bg-ink-2"
          style={"height: calc(" <> @var <> " * 1em)"}
        >
        </span>
      <% :radius -> %>
        <span class="inline-block size-7 border-2 border-ink-2" style={"border-radius: " <> @var}>
        </span>
      <% :avatar -> %>
        <span class="inline-grid max-w-14" style={"width: " <> @var <> "; height: " <> @var}>
          <svg viewBox="0 0 24 24" class="size-full" aria-hidden="true">
            <circle cx="12" cy="12" r="10" fill="var(--o-agent-4)" stroke="var(--o-agent-edge)" />
          </svg>
        </span>
      <% :duration -> %>
        <span
          class="inline-block h-1.5 max-w-14 rounded-full bg-ink-2"
          style={"width: calc(var(--o-sp-1) * #{duration_steps(@token.value)})"}
        >
        </span>
      <% :ease -> %>
        <svg viewBox="-2 -2 44 24" class="h-6 w-11" aria-hidden="true">
          <path d={ease_path(@token.value)} fill="none" stroke="var(--o-ink-2)" stroke-width="1.5" />
        </svg>
      <% :none -> %>
        <span class="text-caption text-graphite">-</span>
    <% end %>
    """
  end

  defp preview_kind(:color, _name), do: :swatch
  defp preview_kind(:shadow, _name), do: :shadow
  defp preview_kind(:font_family, _name), do: :font
  defp preview_kind(:duration, _name), do: :duration
  defp preview_kind(:cubic_bezier, _name), do: :ease
  defp preview_kind(_type, "mix-" <> _), do: :mix
  defp preview_kind(_type, "fs-" <> _), do: :size
  defp preview_kind(_type, "weight-" <> _), do: :weight
  defp preview_kind(_type, "tracking-" <> _), do: :tracking
  # A unitless line height is a multiple of the font size.
  defp preview_kind(:number, "lh-" <> _), do: :line_height
  defp preview_kind(_type, "lh-" <> _), do: :height
  defp preview_kind(_type, "radius" <> _), do: :radius
  defp preview_kind(_type, "av-" <> _), do: :avatar
  defp preview_kind(_type, "sp-" <> _), do: :width
  defp preview_kind(_type, "spacing"), do: :width

  defp preview_kind(_type, name) when name in ~w(control-xs control-sm control hit row row-lg),
    do: :height

  defp preview_kind(_type, _name), do: :none

  @doc """
  How long a duration preview bar is, in 4 px steps: one per 100 ms, at
  least one. "150ms", "0.2s" and ".2s" all read.
  """
  @spec duration_steps(String.t() | nil) :: pos_integer()
  def duration_steps(value) do
    case value |> to_string() |> String.trim() |> leading_zero() |> Float.parse() do
      {ms, "ms"} -> max(1, round(ms / 100))
      {s, "s"} -> max(1, round(s * 10))
      _other -> 1
    end
  end

  defp leading_zero("." <> _ = text), do: "0" <> text
  defp leading_zero(text), do: text

  defp ease_path(value) do
    with [_, args] <- Regex.run(~r/cubic-bezier\(([^)]+)\)/, value || ""),
         [x1, y1, x2, y2] <- args |> String.split(",") |> Enum.map(&parse_number/1),
         true <- Enum.all?([x1, y1, x2, y2], &is_number/1) do
      "M0 20C#{x1 * 40} #{20 - y1 * 20} #{x2 * 40} #{20 - y2 * 20} 40 0"
    else
      _other -> "M0 20L40 0"
    end
  end

  defp parse_number(text) do
    case text |> String.trim() |> leading_zero() |> Float.parse() do
      {number, ""} -> number
      _other -> nil
    end
  end

  attr :chief, :any, required: true

  # Every identity mark in each of its states, as the shared components draw
  # them under the running look (docs/design/STYLE.md, Identity marks).
  defp marks_specimen(assigns) do
    ~H"""
    <h3 class="mt-4 mb-2 text-meta font-semibold text-ink-2">Marks</h3>
    <div id="look-marks" class="grid gap-4 rounded-lg bg-canvas p-4 inset-ring inset-ring-line">
      <ul id="look-marks-presence" class="flex flex-wrap items-end gap-x-5 gap-y-3">
        <li
          :for={presence <- Ontic.Agents.Presence.values()}
          class="grid justify-items-center gap-1.5 text-caption text-graphite"
        >
          <.agent_mark mark={@chief} size={40} presence={presence} harness={:claude} />
          {Ontic.Agents.Presence.word(presence)}
        </li>
        <li
          :for={tile <- [:template, :system, :unknown]}
          class="grid justify-items-center gap-1.5 text-caption text-graphite"
        >
          <.agent_mark mark={tile} size={40} />
          {tile_word(tile)}
        </li>
      </ul>
      <p class="flex flex-wrap items-center gap-2">
        <.harness_name :for={h <- harness_keys()} harness={h} class="text-body-sm" />
      </p>
      <p class="flex flex-wrap items-center gap-2">
        <.profile_tag profile={Ontic.Identity.work_profile_example()} domain={:work} />
        <.profile_tag profile="personal" domain={:personal} />
        <.domain_tag domain={:work} />
        <.domain_tag domain={:personal} />
        <.who actor={:owner}><span class="text-body-sm font-semibold">You</span></.who>
      </p>
      <.runs_on
        harness={:codex}
        model="gpt-5.5-codex"
        profile={Ontic.Identity.work_profile_example()}
        domain={:work}
        permission={:ask}
        class="text-body-sm text-ink-2"
      />
      <.runs_on
        variant={:tags}
        harness={:claude}
        model="opus"
        profile="personal"
        domain={:personal}
        permission={:run_free}
      />
    </div>
    """
  end

  defp tile_word(:template), do: "Template"
  defp tile_word(:system), do: "System"
  defp tile_word(:unknown), do: "Unknown"

  attr :chief, :any, required: true

  defp agent_section(assigns) do
    assigns = assign(assigns, shapes: Enum.with_index(Glyphs.shapes()))

    ~H"""
    <.marks_specimen chief={@chief} />

    <h3 class="mt-5 mb-2 text-meta font-semibold text-ink-2">The twelve silhouettes</h3>
    <ul id="look-silhouettes" class="grid grid-cols-4 gap-x-2 gap-y-3 desk:grid-cols-6">
      <li
        :for={{shape, i} <- @shapes}
        id={"silhouette-" <> shape.id}
        class="grid justify-items-center gap-1 text-center text-caption text-graphite"
      >
        <.agent_mark mark={%{shape: i, hue: rem(i, 8)}} size={32} />
        <span class="text-ink-2">{shape.name}</span>
        <small class="text-caption">{shape.class}</small>
      </li>
    </ul>
    <p class="mt-3.5 flex items-start gap-2 text-meta text-graphite">
      <.icon name="hero-information-circle-mini" class="mt-0.5 size-4 shrink-0" />
      No two live agents share an icon.
    </p>
    """
  end

  attr :version, :map, required: true
  attr :newest, :integer, required: true
  attr :actor, :any, required: true
  attr :replaced_by, :integer, default: nil

  defp version(assigns) do
    assigns =
      assign(assigns,
        v: assigns.version,
        newest?: assigns.version.n == assigns.newest,
        diff: Enum.take(assigns.version.diff, 4),
        more: max(length(assigns.version.diff) - 4, 0)
      )

    ~H"""
    <li id={"version-#{@v.n}"} class="border-t border-line py-3.5 first:border-t-0 first:pt-1">
      <div class="flex items-center gap-2 text-meta">
        <.who actor={@actor}>
          <b class="font-semibold">
            {if @v.n == 1, do: Look.title(@v), else: actor_name(@actor)}
          </b>
        </.who>
        <time
          id={"version-#{@v.n}-at"}
          datetime={DateTime.to_iso8601(@v.inserted_at)}
          class="text-graphite tabular-nums"
        >
          {Ontic.Stamp.stamp(@v.inserted_at)}
        </time>
        <span class="ml-auto rounded-xs bg-well px-1.5 text-caption font-semibold text-graphite">
          v{@v.n}
        </span>
      </div>
      <p :if={@v.n > 1} id={"version-#{@v.n}-what"} class="mt-1.5 text-body-sm font-semibold">
        {Look.title(@v)}
        <span :if={@v.diff != []} class="font-regular text-graphite">
          ({length(@v.diff)} {if length(@v.diff) == 1, do: "token", else: "tokens"})
        </span>
      </p>
      <p :if={@v.ask} class="mt-1.5 border-l-2 border-line-strong pl-2.5 text-meta text-ink-2">
        “{@v.ask}”
      </p>
      <ul :if={@diff != []} class="mt-2 grid gap-1 rounded-sm bg-well px-2.5 py-2 text-caption">
        <li :for={entry <- @diff} class="grid min-w-0 gap-0.5">
          <span class="font-mono text-ink">--{entry["token"]}</span>
          <span
            :for={{key, label} <- [{"light", "Day"}, {"dark", "Night"}, {"value", "Both"}]}
            :if={entry[key]}
            class="flex flex-wrap items-center gap-1"
          >
            <span class="w-9 text-graphite">{label}</span>
            <.chip value={Enum.at(entry[key], 0)} />
            <span class="font-mono text-ink-2">{Enum.at(entry[key], 0)}</span>
            <.icon name="hero-chevron-right-micro" class="size-2.5 text-icon" />
            <.chip value={Enum.at(entry[key], 1)} />
            <span class="font-mono text-ink-2">{Enum.at(entry[key], 1)}</span>
          </span>
        </li>
        <li :if={@more > 0} class="text-graphite">and {@more} more</li>
      </ul>
      <div class="mt-2.5 flex flex-wrap items-center gap-2">
        <span id={"version-#{@v.n}-status"} class="mr-auto text-meta font-semibold text-graphite">
          {if(@v.n > 1 && @v.diff == [], do: "No net change", else: status(@replaced_by))}
        </span>
        <.button
          :if={@v.n > 1 && @v.diff != []}
          id={"undo-#{@v.n}"}
          intent={:recovery}
          size="xs"
          phx-click="undo"
          phx-value-n={@v.n}
          disabled={@replaced_by != nil}
        >
          <.icon name="hero-arrow-uturn-left-micro" class="size-3.5" /> Undo v{@v.n}
        </.button>
        <.button
          :if={not @newest?}
          id={"restore-#{@v.n}"}
          intent={:recovery}
          size="xs"
          phx-click="restore"
          phx-value-n={@v.n}
        >
          Restore v{@v.n}
        </.button>
      </div>
    </li>
    """
  end

  defp actor("agent:" <> id, actors), do: Map.get(actors, id, :unknown)
  defp actor(who, _actors), do: who

  defp actor_name(%{name: name}), do: name
  defp actor_name(:unknown), do: "Unknown agent"
  defp actor_name(who), do: OnticWeb.Live.Look.who(who)

  attr :value, :string, required: true

  defp chip(assigns) do
    ~H"""
    <span
      :if={color?(@value)}
      class="size-3.5 shrink-0 rounded-xs inset-ring inset-ring-line-strong"
      style={"background: " <> @value}
    >
    </span>
    """
  end

  defp color?(value) when is_binary(value),
    do: String.starts_with?(value, ["#", "rgb", "oklch", "hsl"])

  defp color?(_value), do: false

  # The seed's use line, which the page reads in place of the store's, so
  # wording fixed in priv/look/tokens.json shows without a data migration.
  defp use_line(token) do
    case Ontic.Look.Seed.get(token.name) do
      %{use: use} when is_binary(use) -> use
      _other -> token.use
    end
  end
end
