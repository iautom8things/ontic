defmodule OnticWeb.AgentLive.Diff do
  @moduledoc """
  A version's diff against the version before it (ontic.agents.version_diffs).

  A definition reads as lines: each non-blank instruction line, then one
  line each for tools, skills, mcpd mounts, built-in tools, where it runs
  and its permission. The diff lists the lines the newer version removed,
  then the lines it added. Lines both versions hold appear in neither. v1's
  diff is against nothing, so every line reads as added.
  """
  use OnticWeb, :html

  alias Ontic.Agents.{Blueprints, Version}
  alias Ontic.Autonomy
  alias Ontic.Stamp
  alias OnticWeb.AgentComponents

  @diff_shown 8

  @type line :: {:removed | :added, String.t()}

  @doc "The removed lines, then the added lines, from `before` (or nil) to `version`."
  @spec diff(Version.t() | nil, Version.t()) :: [line()]
  def diff(before, version), do: lines_diff(lines(before), lines(version))

  @doc "The same between two lists of lines."
  @spec lines_diff([String.t()], [String.t()]) :: [line()]
  def lines_diff(before, now) do
    ops = List.myers_difference(before, now)
    removed = for {:del, lines} <- ops, line <- lines, do: {:removed, line}
    added = for {:ins, lines} <- ops, line <- lines, do: {:added, line}
    removed ++ added
  end

  @doc "The lines a definition reads as."
  @spec lines(Version.t() | nil) :: [String.t()]
  def lines(nil), do: []

  def lines(%Version{} = v) do
    instructions =
      for line <- String.split(v.instructions || "", "\n"),
          line = String.trim_trailing(line),
          String.trim(line) != "",
          do: line

    # An empty list reads as nothing, so v1 never shows "Skills: none" as
    # something added.
    lists =
      for {label, items} <- [
            {"Tools", v.tools},
            {"Tools switched off", v.tools_off},
            {"Skills", v.skills},
            {"mcpd mounts", v.mcpd_mounts}
          ],
          items not in [nil, []],
          do: "#{label}: " <> Enum.join(items, ", ")

    extras =
      [
        v.blueprint_role &&
          "Blueprint: " <> (Blueprints.label(v.blueprint_role) || v.blueprint_role),
        v.default_instance && "Preferred host: " <> v.default_instance
      ]
      |> Enum.filter(&is_binary/1)

    autonomy_lines = autonomy_lines(v.autonomy)

    instructions ++
      lists ++
      [
        "Built-in tools: " <> if(v.builtin_tools, do: "on", else: "off"),
        "Runs on: #{OnticWeb.Components.Marks.harness_text(v.harness)}, #{v.model}" <>
          if(v.profile, do: " on #{v.profile}", else: ""),
        "Permission: " <> permission(v.permission)
      ] ++ extras ++ autonomy_lines
  end

  @doc "What an agent may send without asking, one line for each setting of its own."
  @spec autonomy_lines(map() | nil) :: [String.t()]
  def autonomy_lines(autonomy) when is_map(autonomy) and map_size(autonomy) > 0 do
    normalized = Autonomy.normalize(autonomy)

    for key <- Autonomy.keys(), Map.has_key?(normalized, key) do
      label = AgentComponents.autonomy_label(key)

      value =
        case normalized[key] do
          true -> "Allow"
          false -> "Ask"
          [] -> "Any"
          list when is_list(list) -> Enum.join(list, ", ")
        end

      "Autonomy: #{label} = #{value}"
    end
  end

  def autonomy_lines(_other), do: []

  @doc "How a permission reads: Run free or Ask me."
  @spec permission(atom()) :: String.t()
  def permission(:run_free), do: "Run free"
  def permission(:ask), do: "Ask me"

  attr :versions, :list, required: true, doc: "version history rows"
  attr :current, :integer, required: true
  attr :open, :map, required: true

  attr :restore?, :boolean,
    default: true,
    doc: "whether an earlier version can come back from here"

  def version_list(assigns) do
    ~H"""
    <ol id="versions">
      <.version_item
        :for={v <- @versions}
        v={v}
        current?={v.n == @current}
        diff={@open[v.n]}
        restore?={@restore?}
      />
    </ol>
    """
  end

  attr :v, :map, required: true

  attr :current?, :boolean, required: true
  attr :diff, :list, default: nil
  attr :restore?, :boolean, required: true

  defp version_item(assigns) do
    {shown, folded} = Enum.split(assigns.diff || [], @diff_shown)
    assigns = assign(assigns, shown: shown, folded: folded)

    ~H"""
    <li
      id={"version-#{@v.n}"}
      class="flex gap-3 border-t border-line py-3.5 first:border-t-0 first:pt-0.5"
    >
      <span class="w-9 shrink-0 text-body font-bold tabular-nums">v{@v.n}</span>
      <div class="min-w-0 flex-1">
        <p :if={@v.what} class="text-body-sm font-semibold">{@v.what}</p>
        <p class="mt-0.5 flex flex-wrap items-center gap-x-1.5 text-meta text-graphite">
          <span id={"version-#{@v.n}-who"}>{@v.who}</span>
          <span aria-hidden="true">·</span>
          <time id={"version-#{@v.n}-at"} datetime={DateTime.to_iso8601(@v.at)} class="tabular-nums">
            {Stamp.stamp(@v.at)}
          </time>
          <span
            :if={@current?}
            id="version-current"
            class="ml-1 rounded-xs bg-well px-1.5 text-caption font-semibold text-ink-2"
          >
            Current
          </span>
        </p>
        <.button
          :if={Map.get(@v, :diff?, @v.n > 1)}
          id={"version-#{@v.n}-toggle"}
          intent={:tertiary}
          size="xs"
          class="mt-2.5"
          phx-click="toggle_version_diff"
          phx-value-n={@v.n}
          aria-expanded={to_string(@diff != nil)}
        >
          {if @diff, do: "Hide changes", else: "Show changes"}
        </.button>
        <ul
          :if={@diff not in [nil, []]}
          id={"version-#{@v.n}-diff"}
          class="mt-2 grid gap-0.5 overflow-x-auto rounded-sm bg-well px-3 py-2 font-mono text-caption leading-caption"
        >
          <.diff_line :for={line <- @shown} line={line} />
          <li :if={@folded != []}>
            <details class="group/more">
              <summary class="cursor-pointer list-none font-sans font-semibold text-graphite hover:text-ink [&::-webkit-details-marker]:hidden">
                <span class="group-open/more:hidden">Show {length(@folded)} more lines</span>
                <span class="hidden group-open/more:inline">Fewer lines</span>
              </summary>
              <ul class="mt-0.5 grid gap-0.5">
                <.diff_line :for={line <- @folded} line={line} />
              </ul>
            </details>
          </li>
        </ul>
        <p :if={@diff == []} id={"version-#{@v.n}-empty-diff"} class="mt-2 text-meta text-graphite">
          No changes to instructions or settings.
        </p>
        <.button
          :if={@restore? and not @current?}
          id={"restore-#{@v.n}"}
          intent={:recovery}
          size="xs"
          class="mt-2.5"
          phx-click="restore"
          phx-value-n={@v.n}
        >
          <.icon name="hero-arrow-uturn-left-micro" class="size-3.5" /> Restore v{@v.n}
        </.button>
      </div>
    </li>
    """
  end

  attr :line, :any, required: true

  @doc "One line of a diff, removed or added."
  def diff_line(%{line: {kind, text}} = assigns) do
    assigns = assign(assigns, kind: kind, text: text)

    ~H"""
    <li
      data-diff={@kind}
      class={[
        "flex gap-2 whitespace-pre-wrap",
        if(@kind == :removed, do: "text-stuck-ink", else: "text-live-ink")
      ]}
    >
      <span aria-hidden="true" class="shrink-0">{if @kind == :removed, do: "−", else: "+"}</span>
      <span class="sr-only">{if @kind == :removed, do: "Removed: ", else: "Added: "}</span>
      <span class="min-w-0">{@text}</span>
    </li>
    """
  end
end
