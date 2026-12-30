defmodule OnticWeb.Components.Marks do
  @moduledoc """
  Identity marks, imported into every LiveView and component through
  `OnticWeb`'s html_helpers (docs/design/STYLE.md, Identity marks;
  ontic.web.shell.req.agent_marks). Each kind of thing has one mark, so you
  know who or what before you read a word:

    * an agent or a worker: `agent_mark/1`, its stored pick or a neutral
      tile, with the presence ring on live rows and the harness badge;
    * any actor: `who/1`, an agent's mark, a person's initials or a system
      tile;
    * a harness: `harness_mark/1` and `harness_name/1`, a glyph in the
      harness's color (ontic.web.threads.req.harness_marks);
    * where an agent runs: `runs_on/1`, harness, model and effort, profile
      with its domain, permission, always in that order;
    * a profile: `profile_tag/1`, tinted by its domain; a domain:
      `domain_tag/1`;
    * a machine: `instance_tag/1`, a rack and its monospace name.

  Presence words come from `Ontic.Agents.Presence`, never from a template.
  `harness_text/1` is a harness's plain name for text that cannot hold a
  mark: a document title, a flash, a select option, aria text, a brief an
  agent reads.
  """
  use Phoenix.Component

  import OnticWeb.CoreComponents, only: [icon: 1]

  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Harness
  alias Ontic.Harness.Models
  alias Ontic.HostCatalog.Accounts
  alias OnticWeb.Glyphs

  ## Agents

  @sizes %{
    14 => "size-3.5",
    20 => "size-(--o-av-20)",
    24 => "size-(--o-av-24)",
    32 => "size-(--o-av-32)",
    40 => "size-(--o-av-40)",
    56 => "size-(--o-av-56)"
  }

  @tiles %{
    template: "hero-wrench-screwdriver",
    system: "hero-circle-stack",
    remote: "hero-globe-alt",
    unknown: "hero-question-mark-circle",
    harness: "hero-chat-bubble-left-right"
  }

  @doc """
  An agent's mark, `[data-mark]`: the pick `Ontic.Agents.Icon.mark_for/1`
  gives a chat agent or a worker (`data-mark="pick"`, its icon), or a
  neutral tile for a template and a worker stored before picks
  (`template`), a system agent (`system`), an agent on another of
  the owner's machines, whose pick stays there (`remote`), or an unknown
  actor (`unknown`).

    * `presence` (live rows only): a ring outside the shape, green while
      working, orange while it waits on the owner, red when stuck; none when
      idle or off. A row that shows the orange count passes no waiting
      presence, so it draws no orange ring.
    * `harness`: a badge at the bottom right with the harness's mark, from
      32 px up.
    * `label`: what a screen reader hears, with the presence word and the
      harness after it; without one the mark is hidden from it.
  """
  attr :mark, :any, required: true, doc: "Ontic.Agents.Icon.mark_for/1's value"
  attr :size, :integer, default: 32, values: [14, 20, 24, 32, 40, 56]
  attr :presence, :atom, default: nil, values: [nil | Presence.values()]
  attr :harness, :atom, default: nil

  attr :badge, :boolean,
    default: true,
    doc: "false where the row draws the harness in its own column"

  attr :label, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global

  def agent_mark(assigns) do
    kind = mark_kind(assigns.mark)

    assigns =
      assign(assigns,
        kind: kind,
        # A plain thread's mark is its harness's, so it needs no badge.
        badge?:
          assigns.badge and assigns.harness != nil and assigns.size >= 32 and kind != "harness"
      )

    ~H"""
    <span
      class={["relative inline-grid shrink-0 place-items-center", Map.fetch!(sizes(), @size), @class]}
      data-mark={@kind}
      data-presence={@presence}
      data-harness={@harness}
      role={@label && "img"}
      aria-label={@label && spoken(@label, @presence, @harness)}
      aria-hidden={!@label && "true"}
      {@rest}
    >
      <span
        :if={Presence.ring?(@presence)}
        aria-hidden="true"
        data-ring={@presence}
        class={["pointer-events-none absolute rounded-round", ring_class(@presence, @size)]}
      >
      </span>
      <%= cond do %>
        <% @kind == "pick" -> %>
          <Glyphs.agent_icon
            shape={@mark.shape}
            hue={@mark.hue}
            size={@size}
            data-dup={@mark[:dup] && "true"}
          />
        <% @kind == "harness" and @harness != nil -> %>
          <span class="grid size-full place-items-center rounded-lg bg-well inset-ring inset-ring-line">
            <.harness_mark harness={@harness} class={tile_icon(@size)} />
          </span>
        <% true -> %>
          <span class="grid size-full place-items-center rounded-lg bg-well text-icon inset-ring inset-ring-line">
            <.icon name={Map.fetch!(tiles(), @mark)} class={tile_icon(@size)} />
          </span>
      <% end %>
      <span
        :if={@badge?}
        aria-hidden="true"
        data-badge={@harness}
        class={[
          "absolute grid place-items-center rounded-round bg-raised inset-ring inset-ring-line",
          badge_class(@size)
        ]}
      >
        <.harness_mark harness={@harness} class={badge_mark(@size)} />
      </span>
    </span>
    """
  end

  defp sizes, do: @sizes
  defp tiles, do: @tiles

  defp mark_kind(%{shape: _, hue: _}), do: "pick"

  defp mark_kind(tile) when tile in [:template, :system, :remote, :unknown, :harness],
    do: Atom.to_string(tile)

  defp spoken(label, presence, harness) do
    [label, presence && Presence.word(presence), harness && "on " <> Harness.label(harness)]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join(", ")
  end

  # The ring sits outside the shape: 2 px at 32 px and up, 1.5 px below.
  defp ring_class(presence, size) when size >= 32, do: ["-inset-1 border-2", ring_color(presence)]
  defp ring_class(presence, _size), do: ["-inset-0.75 border-[1.5px]", ring_color(presence)]

  defp ring_color(:working), do: "border-live"
  defp ring_color(:waiting), do: "border-turn-ink"
  defp ring_color(:stuck), do: "border-stuck"

  defp tile_icon(size) when size >= 56, do: "size-8"
  defp tile_icon(size) when size >= 40, do: "size-5.5"
  defp tile_icon(size) when size >= 32, do: "size-4.5"
  defp tile_icon(_size), do: "size-3.5"

  defp badge_class(32), do: "-right-1.25 -bottom-1.25 size-3.75"
  defp badge_class(40), do: "-right-1.5 -bottom-1.5 size-4.25"
  defp badge_class(56), do: "-right-1.5 -bottom-1.5 size-5.5"

  defp badge_mark(32), do: "size-2.25"
  defp badge_mark(40), do: "size-2.5"
  defp badge_mark(56), do: "size-3.25"

  @doc """
  Any actor's mark (ontic.web.shell.req.agent_marks): an agent or a worker
  through `agent_mark/1`, the owner as initials in a circle tinted
  kind-person, `:system` as the system tile, `:remote` as the remote
  tile, anything else as the unknown tile. The inner block, when given, is the actor's name after the mark.
  """
  attr :actor, :any, required: true
  attr :size, :integer, default: 20, values: [20, 24, 32, 40]
  attr :class, :any, default: nil
  slot :inner_block

  def who(assigns) do
    assigns = assign(assigns, :resolved, resolve(assigns.actor))

    ~H"""
    <span class={["inline-flex min-w-0 items-center gap-1.5", @class]} data-who={who_kind(@resolved)}>
      <%= case @resolved do %>
        <% {:person, initials} -> %>
          <span
            aria-hidden="true"
            class={[
              "grid shrink-0 place-items-center rounded-round bg-person font-bold text-ink",
              Map.fetch!(sizes(), @size),
              if(@size >= 32, do: "text-meta", else: "text-caption")
            ]}
          >
            {initials}
          </span>
        <% mark -> %>
          <.agent_mark mark={mark} size={@size} />
      <% end %>
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp resolve(actor) when actor in [:owner, "owner"],
    do: {:person, Ontic.Identity.mark()}

  defp resolve(%{kind: :person, name: name}) when is_binary(name), do: resolve_person_name(name)

  defp resolve(%{kind_key: "person", name: name}) when is_binary(name),
    do: resolve_person_name(name)

  defp resolve(tile) when tile in [:system, :remote], do: tile
  defp resolve("system:" <> _), do: :system
  defp resolve(actor), do: Icon.mark_for(actor)

  defp resolve_person_name(name) do
    trimmed = String.trim(name)

    cond do
      trimmed == "" ->
        :unknown

      Ontic.Identity.owner_name?(trimmed) ->
        {:person, Ontic.Identity.mark()}

      true ->
        initials =
          trimmed
          |> String.split()
          |> Enum.take(2)
          |> Enum.map_join(&String.first/1)
          |> String.upcase()

        {:person, initials}
    end
  end

  defp who_kind({:person, _initials}), do: "person"
  defp who_kind(mark), do: mark_kind(mark)

  ## Harnesses

  # Official brand logos (MIT-licensed monochrome vector paths on 24x24):
  # Claude starburst, OpenAI/Codex blossom knot, Google Antigravity arch,
  # and xAI Grok planetary slash orbit.
  @harness_marks %{
    claude:
      "M4.709 15.955l4.72-2.647.08-.23-.08-.128H9.2l-.79-.048-2.698-.073-2.339-.097-2.266-.122-.571-.121L0 11.784l.055-.352.48-.321.686.06 1.52.103 2.278.158 1.652.097 2.449.255h.389l.055-.157-.134-.098-.103-.097-2.358-1.596-2.552-1.688-1.336-.972-.724-.491-.364-.462-.158-1.008.656-.722.881.06.225.061.893.686 1.908 1.476 2.491 1.833.365.304.145-.103.019-.073-.164-.274-1.355-2.446-1.446-2.49-.644-1.032-.17-.619a2.97 2.97 0 01-.104-.729L6.283.134 6.696 0l.996.134.42.364.62 1.414 1.002 2.229 1.555 3.03.456.898.243.832.091.255h.158V9.01l.128-1.706.237-2.095.23-2.695.08-.76.376-.91.747-.492.584.28.48.685-.067.444-.286 1.851-.559 2.903-.364 1.942h.212l.243-.242.985-1.306 1.652-2.064.73-.82.85-.904.547-.431h1.033l.76 1.129-.34 1.166-1.064 1.347-.881 1.142-1.264 1.7-.79 1.36.073.11.188-.02 2.856-.606 1.543-.28 1.841-.315.833.388.091.395-.328.807-1.969.486-2.309.462-3.439.813-.042.03.049.061 1.549.146.662.036h1.622l3.02.225.79.522.474.638-.079.485-1.215.62-1.64-.389-3.829-.91-1.312-.329h-.182v.11l1.093 1.068 2.006 1.81 2.509 2.33.127.578-.322.455-.34-.049-2.205-1.657-.851-.747-1.926-1.62h-.128v.17l.444.649 2.345 3.521.122 1.08-.17.353-.608.213-.668-.122-1.374-1.925-1.415-2.167-1.143-1.943-.14.08-.674 7.254-.316.37-.729.28-.607-.461-.322-.747.322-1.476.389-1.924.315-1.53.286-1.9.17-.632-.012-.042-.14.018-1.434 1.967-2.18 2.945-1.726 1.845-.414.164-.717-.37.067-.662.401-.589 2.388-3.036 1.44-1.882.93-1.086-.006-.158h-.055L4.132 18.56l-1.13.146-.487-.456.061-.746.231-.243 1.908-1.312-.006.006z",
    codex:
      "M9.205 8.658v-2.26c0-.19.072-.333.238-.428l4.543-2.616c.619-.357 1.356-.523 2.117-.523 2.854 0 4.662 2.212 4.662 4.566 0 .167 0 .357-.024.547l-4.71-2.759a.797.797 0 00-.856 0l-5.97 3.473zm10.609 8.8V12.06c0-.333-.143-.57-.429-.737l-5.97-3.473 1.95-1.118a.433.433 0 01.476 0l4.543 2.617c1.309.76 2.189 2.378 2.189 3.948 0 1.808-1.07 3.473-2.76 4.163zM7.802 12.703l-1.95-1.142c-.167-.095-.239-.238-.239-.428V5.899c0-2.545 1.95-4.472 4.591-4.472 1 0 1.927.333 2.712.928L8.23 5.067c-.285.166-.428.404-.428.737v6.898zM12 15.128l-2.795-1.57v-3.33L12 8.658l2.795 1.57v3.33L12 15.128zm1.796 7.23c-1 0-1.927-.332-2.712-.927l4.686-2.712c.285-.166.428-.404.428-.737v-6.898l1.974 1.142c.167.095.238.238.238.428v5.233c0 2.545-1.974 4.472-4.614 4.472zm-5.637-5.303l-4.544-2.617c-1.308-.761-2.188-2.378-2.188-3.948A4.482 4.482 0 014.21 6.327v5.423c0 .333.143.571.428.738l5.947 3.449-1.95 1.118a.432.432 0 01-.476 0zm-.262 3.9c-2.688 0-4.662-2.021-4.662-4.519 0-.19.024-.38.047-.57l4.686 2.71c.286.167.571.167.856 0l5.97-3.448v2.26c0 .19-.07.333-.237.428l-4.543 2.616c-.619.357-1.356.523-2.117.523zm5.899 2.83a5.947 5.947 0 005.827-4.756C22.287 18.339 24 15.84 24 13.296c0-1.665-.713-3.282-1.998-4.448.119-.5.19-.999.19-1.498 0-3.401-2.759-5.947-5.946-5.947-.642 0-1.26.095-1.88.31A5.962 5.962 0 0010.205 0a5.947 5.947 0 00-5.827 4.757C1.713 5.447 0 7.945 0 10.49c0 1.666.713 3.283 1.998 4.448-.119.5-.19 1-.19 1.499 0 3.401 2.759 5.946 5.946 5.946.642 0 1.26-.095 1.88-.309a5.96 5.96 0 004.162 1.713z",
    antigravity:
      "M21.751 22.607c1.34 1.005 3.35.335 1.508-1.508C17.73 15.74 18.904 1 12.037 1 5.17 1 6.342 15.74.815 21.1c-2.01 2.009.167 2.511 1.507 1.506 5.192-3.517 4.857-9.714 9.715-9.714 4.857 0 4.522 6.197 9.714 9.715z",
    grok:
      "M9.27 15.29l7.978-5.897c.391-.29.95-.177 1.137.272.98 2.369.542 5.215-1.41 7.169-1.951 1.954-4.667 2.382-7.149 1.406l-2.711 1.257c3.889 2.661 8.611 2.003 11.562-.953 2.341-2.344 3.066-5.539 2.388-8.42l.006.007c-.983-4.232.242-5.924 2.75-9.383.06-.082.12-.164.179-.248l-3.301 3.305v-.01L9.267 15.292M7.623 16.723c-2.792-2.67-2.31-6.801.071-9.184 1.761-1.763 4.647-2.483 7.166-1.425l2.705-1.25a7.808 7.808 0 00-1.829-1A8.975 8.975 0 005.984 5.83c-2.533 2.536-3.33 6.436-1.962 9.764 1.022 2.487-.653 4.246-2.34 6.022-.599.63-1.199 1.259-1.682 1.925l7.62-6.815"
  }

  # Each class is written out whole, so Tailwind's scan finds it.
  @harness_colors %{
    claude: "text-harness-claude",
    codex: "text-harness-codex",
    antigravity: "text-harness-antigravity",
    grok: "text-harness-grok"
  }

  @doc "The harnesses with a mark and a color."
  @spec harness_keys() :: [Harness.harness()]
  def harness_keys, do: [:claude, :codex, :antigravity, :grok]

  @doc "The text color class a harness's mark and name share."
  @spec harness_color(Harness.harness()) :: String.t()
  def harness_color(harness), do: Map.fetch!(@harness_colors, harness)

  @doc """
  A harness's plain name, for text that cannot hold a mark: a document
  title, a flash, a select option, aria text, a brief an agent reads.
  Anywhere a mark fits, use `harness_name/1`.
  """
  @spec harness_text(Harness.harness() | String.t()) :: String.t()
  def harness_text(harness) when is_binary(harness),
    do: harness |> String.to_existing_atom() |> harness_text()

  def harness_text(harness), do: Harness.label(harness)

  @doc """
  SVG symbol sprite defining the four harness brand logos once in the root
  layout so every `harness_mark/1` emits a tiny `<use>` reference instead of
  repeating kilobytes of path data across lists, cards and streams.
  """
  def harness_sprite(assigns) do
    assigns = assign(assigns, :marks, @harness_marks)

    ~H"""
    <svg
      id="ontic-harness-sprite"
      aria-hidden="true"
      width="0"
      height="0"
      class="pointer-events-none absolute size-0 overflow-hidden"
    >
      <defs>
        <symbol :for={{harness, d} <- @marks} id={"o-harness-#{harness}"} viewBox="0 0 24 24">
          <path d={d} fill-rule="evenodd" clip-rule="evenodd" />
        </symbol>
      </defs>
    </svg>
    """
  end

  @doc """
  A harness's brand logo on a 24 unit viewBox filled in the harness's color:
  Claude's starburst, OpenAI/Codex's knot, Google Antigravity's arch, and
  Grok's planetary slash. References the symbol emitted by `harness_sprite/1`.
  """
  attr :harness, :atom, required: true
  attr :class, :any, default: "size-3.5"

  attr :color, :boolean,
    default: true,
    doc: "false takes the text color around it, as on a lit ink fill"

  attr :rest, :global

  def harness_mark(assigns) do
    _ = Map.fetch!(@harness_marks, assigns.harness)

    ~H"""
    <svg
      class={["inline-block shrink-0", @color && harness_color(@harness), @class]}
      viewBox="0 0 24 24"
      aria-hidden="true"
      data-harness={@harness}
      fill="currentColor"
      {@rest}
    >
      <use href={"#o-harness-#{@harness}"} />
    </svg>
    """
  end

  @doc "A harness's mark and name, both in its color."
  attr :harness, :atom, required: true
  attr :class, :any, default: nil
  attr :mark, :any, default: "size-3.5", doc: "the mark's size class"

  def harness_name(assigns) do
    ~H"""
    <span
      class={[
        "inline-flex shrink-0 items-baseline gap-1.5 font-semibold",
        harness_color(@harness),
        @class
      ]}
      phx-no-format
    ><.harness_mark harness={@harness} class={["self-center", @mark]} />{Harness.label(@harness)}</span>
    """
  end

  ## Where an agent runs

  @doc """
  Where an agent runs, always in this order: the harness's mark and name,
  the model and its effort, the profile tinted by its domain, and the
  permission. `:line` reads as one phrase, "Claude, Opus, High on
  work, asks you first", for a row or a sentence; `:tags` lays the same facts out as tags,
  for a header or a summary.
  """
  attr :harness, :atom,
    default: nil,
    doc: "nil leaves the harness out, as where a picker shows it"

  attr :cut, :boolean,
    default: false,
    doc:
      "tags in a row with no room to wrap: the harness's name ends in an ellipsis, or leaves its mark alone (`.o-cut-name`)"

  attr :model, :string, default: nil
  attr :effort, :string, default: nil
  attr :profile, :string, default: nil
  attr :account, :string, default: nil, doc: "the name of the profile's account, read instead"
  attr :domain, :atom, default: nil
  attr :permission, :atom, default: nil, values: [nil, :ask, :run_free]
  attr :variant, :atom, default: :line, values: [:line, :tags]
  attr :period, :boolean, default: false, doc: "ends the line variant with a period"
  attr :id, :string, default: nil
  attr :class, :any, default: nil

  def runs_on(%{variant: :tags} = assigns) do
    ~H"""
    <ul
      id={@id}
      aria-label="Runs on"
      data-runs-on="tags"
      class={[
        "flex min-w-0 items-center gap-1.5",
        if(@cut, do: "o-cut-tags", else: "flex-wrap"),
        @class
      ]}
    >
      <li
        :if={@harness}
        class={[tag_class(), @cut && "o-cut-name"]}
        data-slot="harness"
      >
        <.harness_name :if={!@cut} harness={@harness} mark="size-3" class="gap-1" />
        <.harness_mark :if={@cut} harness={@harness} class="size-3 shrink-0 self-center" />
        <span :if={@cut} class={["truncate", harness_color(@harness)]}>
          {Harness.label(@harness)}
        </span>
      </li>
      <li :if={@model} class={[tag_class(), "text-ink-2"]} data-slot="model">
        {model_words(@harness, @model, @effort, @profile)}
      </li>
      <li :if={@profile} class="inline-flex" data-slot="profile">
        <.profile_tag profile={@profile} account={@account} domain={@domain} />
      </li>
      <li :if={@permission} class={[tag_class(), "gap-1 text-ink-2"]} data-slot="permission">
        <.icon name="hero-shield-check-micro" class="size-3 shrink-0" />{permission_word(@permission)}
      </li>
    </ul>
    """
  end

  def runs_on(assigns) do
    assigns =
      assign(assigns,
        profile_period: assigns.period and is_nil(assigns.permission),
        # The comma before the permission rides with the profile tag, so a
        # wrap never starts a line with it (", runs free").
        trail: assigns.period or assigns.permission != nil
      )

    ~H"""
    <span id={@id} data-runs-on="line" class={["min-w-0", @class]} phx-no-format><.harness_name harness={@harness} /><%= if @model do %>, {model_words(@harness, @model, @effort, @profile)}<% end %><%= if @profile do %> on <span class={@trail && "whitespace-nowrap"}><.profile_tag profile={@profile} account={@account} domain={@domain} class={@trail && "pr-0.5"} /><%= if @permission do %>,<% end %><%= if @profile_period do %>.<% end %></span><% end %><%= if @permission do %><%= if !@profile do %>,<% end %> {permission_phrase(@permission)}<% end %><%= if @period and (is_nil(@profile) or not @profile_period) do %>.<% end %></span>
    """
  end

  @doc """
  The facts `runs_on/1` draws for a definition version (its profile's
  domain from `Ontic.Domains`) or a session (the domain it recorded), so
  a worker reads from its own session, never its template.
  """
  @spec runs(map()) :: map()
  def runs(%Ontic.Sessions.Session{} = s),
    do: %{
      harness: s.harness,
      model: s.model,
      effort: s.effort,
      profile: s.profile,
      domain: s.domain
    }

  def runs(%{harness: harness, profile: profile} = version) do
    %{
      harness: harness,
      model: Map.get(version, :model),
      effort: Map.get(version, :effort),
      profile: profile,
      account: profile && Ontic.Logins.name({harness, profile}),
      domain: profile && Ontic.Domains.domain_of({harness, profile}),
      permission: Map.get(version, :permission)
    }
  end

  defp tag_class,
    do:
      "inline-flex shrink-0 items-center rounded-xs bg-well px-1.5 text-caption leading-caption font-semibold"

  @doc """
  The model and effort as they read in a sentence, through the one model
  list: "Opus, High" after Claude's name, since "Claude, Claude Opus"
  says the harness twice, and "Haiku 5.5" for a full Claude id. Given the
  profile, it reads the profile catalog's label, as the composer's switch
  does ("Opus 5.5"). A model
  the harness names by number keeps its name ("Grok, Grok 4.7"), since
  "Grok, 4.7" reads as a version. A subagent's row and drawer read it too.
  """
  @spec model_words(atom() | nil, String.t(), String.t() | atom() | nil, String.t() | nil) ::
          String.t()
  def model_words(harness, model, effort, profile \\ nil) do
    words = harness |> label(profile, model) |> after_harness(harness)
    if effort in [nil, ""], do: words, else: "#{words}, #{Models.effort_label(effort)}"
  end

  # With a harness, the label the composer's switch reads ("Opus 5.5" from
  # the profile's catalog), so a model reads one way on every surface.
  defp label(nil, _profile, model), do: Models.label(model)
  defp label(harness, profile, model), do: Models.label(harness, profile, model)

  defp after_harness(words, nil), do: words

  defp after_harness(words, harness) do
    case String.split(words, Harness.label(harness) <> " ", parts: 2) do
      ["", <<first::utf8, _::binary>> = rest] when first in ?A..?Z -> rest
      _other -> words
    end
  end

  @doc """
  A model's one word for a tight row beside its harness's mark
  (`Models.short/1`: "Opus", "Astra", "Neon"). A model the harness names
  by number keeps its whole name ("Grok 4.7"), as `model_words/4` does,
  since the one word would only repeat the harness.
  """
  @spec model_word(atom() | nil, String.t()) :: String.t()
  def model_word(harness, model) do
    word = Models.short(model)
    if harness && word == Harness.label(harness), do: Models.label(model), else: word
  end

  @doc ~s(A permission in words: "Ask me" or "Run free".)
  @spec permission_word(:ask | :run_free) :: String.t()
  def permission_word(:ask), do: "Ask me"
  def permission_word(:run_free), do: "Run free"

  # The permission inside a sentence, after where the agent runs.
  defp permission_phrase(:ask), do: "asks you first"
  defp permission_phrase(:run_free), do: "runs free"

  ## Profiles and domains

  @domain_text %{work: "text-domain-work", personal: "text-domain-personal"}
  @domain_icons %{work: "hero-briefcase-micro", personal: "hero-home-micro"}

  @doc ~s(A domain in words: "Work" or "Personal".)
  @spec domain_word(:work | :personal) :: String.t()
  def domain_word(:work), do: "Work"
  def domain_word(:personal), do: "Personal"

  @doc """
  A profile's tag, `[data-profile]`: its name tinted by its domain, after
  the domain's mark. A profile with no known domain reads neutral. With `account`, the
  name of the account it is signed in to, the tag reads that instead, as every picker does.
  `default` says on hover that it is the program's own login.
  With `short` it reads the account's organization, or its email without one, and its
  title still says the whole name.
  """
  attr :profile, :string, required: true
  attr :account, :string, default: nil
  attr :short, :boolean, default: false
  attr :domain, :atom, default: nil, values: [nil, :work, :personal]
  attr :class, :any, default: nil

  def profile_tag(assigns) do
    account = if assigns.short, do: Accounts.short(assigns.account), else: assigns.account
    assigns = assign(assigns, :text, account || assigns.profile)

    ~H"""
    <span
      data-profile={@profile}
      data-account={@account != nil}
      data-domain={@domain}
      title={@account || (@profile == "default" && "The program's own login. No profile is picked.")}
      class={[
        tag_class(),
        "gap-1",
        @account && "min-w-0 max-w-full shrink!",
        Map.get(domain_text(), @domain, "text-ink-2"),
        @class
      ]}
      phx-no-format
    ><.icon :if={@domain} name={Map.fetch!(domain_icons(), @domain)} class="size-3 shrink-0" /><span class={@account && "truncate"}>{@text}</span></span>
    """
  end

  @doc """
  A domain's mark alone, in its tint, where a profile's name has no room
  (the composer's model switch on the phone). The words go in the
  control's aria-label.
  """
  attr :domain, :atom, required: true, values: [:work, :personal]
  attr :class, :any, default: nil

  def domain_mark(assigns) do
    ~H"""
    <span
      data-domain={@domain}
      class={["inline-flex shrink-0", Map.fetch!(domain_text(), @domain), @class]}
    >
      <.icon name={Map.fetch!(domain_icons(), @domain)} class="size-3" />
    </span>
    """
  end

  @doc "A domain's tag, `[data-domain]`: its mark and its word in its tint."
  attr :domain, :atom, required: true, values: [:work, :personal]
  attr :id, :string, default: nil
  attr :class, :any, default: nil

  def domain_tag(assigns) do
    ~H"""
    <span
      id={@id}
      data-domain={@domain}
      class={[tag_class(), "gap-1", Map.fetch!(domain_text(), @domain), @class]}
      phx-no-format
    ><.icon name={Map.fetch!(domain_icons(), @domain)} class="size-3 shrink-0" />{domain_word(@domain)}</span>
    """
  end

  @doc """
  A space's tag, `[data-space]`: its mark in a small tile and its name, in
  its tint (space-1 to space-4), so a space reads apart from its domain
  and from the other spaces (`Ontic.Spaces`).
  """
  attr :space, :map, required: true, doc: "an `Ontic.Spaces.Space`"
  attr :id, :string, default: nil
  attr :class, :any, default: nil

  def space_tag(assigns) do
    ~H"""
    <span
      id={@id}
      data-space={@space.slug}
      class={[tag_class(), "gap-1", space_text(@space.tint), @class]}
      phx-no-format
    ><b class="text-caption leading-flat font-bold">{@space.mark}</b>{@space.label}</span>
    """
  end

  @doc "The text class of a space tint: text-space-1 to text-space-4."
  @spec space_text(String.t()) :: String.t()
  def space_text("space-1"), do: "text-space-1"
  def space_text("space-2"), do: "text-space-2"
  def space_text("space-3"), do: "text-space-3"
  def space_text("space-4"), do: "text-space-4"

  @doc "The fill class of a space tint: bg-space-1 to bg-space-4."
  @spec space_fill(String.t()) :: String.t()
  def space_fill("space-1"), do: "bg-space-1"
  def space_fill("space-2"), do: "bg-space-2"
  def space_fill("space-3"), do: "bg-space-3"
  def space_fill("space-4"), do: "bg-space-4"

  ## Machines

  @doc """
  The same rack and monospace nameplate identify local and peer machines.
  `variant={:pill}` is the quiet label for a line that repeats down a list, such as a
  thread row's, where a column of ink plates would outweigh the names. A name too long
  for its line is cut at the end and reads whole in the tooltip, or with `whole` goes on
  on a second line.
  """
  attr :name, :string, required: true
  attr :id, :string, default: nil
  attr :variant, :atom, default: :plate, values: [:plate, :pill]
  attr :whole, :boolean, default: false
  attr :class, :any, default: nil

  def instance_tag(assigns) do
    ~H"""
    <span
      id={@id}
      data-instance={@name}
      title={@name}
      class={[
        "inline-flex min-w-0 items-center gap-1 font-mono text-caption",
        if(@variant == :plate,
          do: "max-w-full rounded-sm bg-ink px-1.5 py-0.5 font-medium text-canvas",
          else: "max-w-full rounded-full bg-well px-1.5 text-ink-2 inset-ring inset-ring-line-strong"
        ),
        @class
      ]}
    >
      <.icon
        name="hero-server-stack-micro"
        class={["shrink-0", if(@variant == :plate, do: "size-3.5", else: "size-3 text-icon")]}
      />
      <span class={if(@whole, do: "min-w-0 wrap-anywhere", else: "truncate")}>{@name}</span>
    </span>
    """
  end

  defp domain_text, do: @domain_text
  @doc "A domain's icon by name, for a menu item that draws its own icon."
  @spec domain_icon(:work | :personal) :: String.t()
  def domain_icon(domain), do: Map.fetch!(domain_icons(), domain)

  defp domain_icons, do: @domain_icons
end
