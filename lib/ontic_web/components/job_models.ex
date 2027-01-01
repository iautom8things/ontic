defmodule OnticWeb.JobModels do
  @moduledoc """
  "Which model does what" on Profiles and models (ontic.house.req.settings_card): a row for each
  kind of job, with what the owner picked for Work and for Personal. `part/1` is one of those as a
  page shows it, this machine's own or that of a linked one.
  """
  use OnticWeb, :html

  alias Ontic.{House, Instances, Logins}
  alias Ontic.Harness.Models

  @type pick :: %{
          harness: atom(),
          profile: String.t(),
          model: String.t(),
          label: String.t(),
          account: String.t() | nil
        }
  @type part :: %{
          domain: :work | :personal,
          saved: pick() | nil,
          why: String.t() | nil,
          automatic: pick() | nil,
          off?: boolean(),
          from_before?: boolean()
        }

  @doc "What a page shows of `setting`."
  @spec part(House.setting()) :: part()
  def part(setting) do
    setting
    |> Map.take([:domain, :why, :from_before?])
    |> Map.merge(%{
      saved: shown(setting.saved),
      automatic: shown(setting.automatic),
      off?: Instances.starter?()
    })
  end

  defp shown(nil), do: nil

  defp shown(%{harness: harness, profile: profile, model: model}),
    do: %{
      harness: harness,
      profile: profile,
      model: model,
      label: Models.label(harness, profile, model),
      account: Logins.name({harness, profile})
    }

  @doc "What Automatic runs, in words."
  @spec automatic(part()) :: String.t()
  def automatic(%{automatic: %{} = pick}), do: "#{pick.label} on #{pick.account || pick.profile}"
  def automatic(%{off?: true}), do: "Off until you pick a model"
  def automatic(%{domain: domain}), do: "No Claude login for #{domain}"

  attr :id, :string, required: true
  attr :part, :map, required: true
  attr :class, :any, default: nil

  attr :work_names?, :boolean,
    default: false,
    doc: "whether the Work model stands in for some of what this domain has no model for"

  @doc "The pick of one domain, or Automatic with what that is now, and why a pick does not run."
  def pick(assigns) do
    ~H"""
    <div id={@id} class={["grid min-w-0 gap-1", @class]}>
      <p class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-body-sm">
        <%= if @part.saved && !@part.why do %>
          <.harness_mark harness={@part.saved.harness} class="size-4" />
          <span class="min-w-0 font-semibold wrap-anywhere text-ink">{@part.saved.label}</span>
          <.profile_tag
            profile={@part.saved.profile}
            account={@part.saved.account}
            domain={@part.domain}
          />
        <% else %>
          <span class="font-semibold text-ink">Automatic</span>
          <span class="min-w-0 wrap-anywhere text-graphite">{automatic(@part)}</span>
        <% end %>
      </p>
      <p :if={@part.why} id={@id <> "-why"} class="text-meta text-pretty text-ink-2">
        {@part.saved.label} waits. {@part.why}
      </p>
      <p
        :if={@work_names? and !@part.automatic and (!@part.saved or @part.why)}
        id={@id <> "-none"}
        class="text-meta text-pretty text-graphite"
      >
        The Work model names threads that run on a work login. Others keep their first words as the title.
      </p>
    </div>
    """
  end

  defp runs_work?(part),
    do: part.domain == :work and ((part.saved != nil and !part.why) or part.automatic != nil)

  @doc "What became of the pick for both domains, or nil."
  @spec from_before([part()]) :: String.t() | nil
  def from_before([_, _] = parts) do
    case Enum.split_with(parts, & &1.from_before?) do
      {[kept], [other]} ->
        "Your pick from before stays for #{domain_word(kept.domain)}. " <>
          "#{domain_word(other.domain)} is on Automatic now."

      _both_or_none ->
        nil
    end
  end

  def from_before(_parts), do: nil

  ## Changing one

  @doc "What the sheet of `domain` starts with, or nil where `small` has no such domain."
  @spec edit(map(), String.t()) :: map() | nil
  def edit(small, domain) do
    with %{} = part <- Enum.find(small.parts, &(to_string(&1.domain) == domain)) do
      automatic = %{harness: nil, profile: nil, model: nil}
      pick = Map.take(part.saved || automatic, [:harness, :profile, :model])
      Map.merge(pick, %{domain: part.domain, was: part[:seen]})
    end
  end

  @doc "`edit` on the login they tapped, with its model when that one has it too, or on Automatic."
  @spec change(map(), map(), map()) :: map()
  def change(edit, small, %{"harness" => harness, "profile" => profile}) do
    case Enum.find(
           small.choices[edit.domain],
           &(to_string(&1.harness) == harness and &1.profile == profile)
         ) do
      %{models: [first | _] = models} = choice ->
        kept = choice.harness == edit.harness && Enum.find(models, &(&1.id == edit.model))
        # Claude's smallest model is enough for these.
        smallest = choice.harness == :claude && Enum.find(models, &(&1.id == "haiku"))
        model = (kept || smallest || first).id
        %{edit | harness: choice.harness, profile: choice.profile, model: model}

      _gone ->
        edit
    end
  end

  def change(edit, _small, %{"model" => model}), do: %{edit | model: model}
  def change(edit, _small, _automatic), do: %{edit | harness: nil, profile: nil, model: nil}

  @doc "What Save writes: the pick of the open sheet and, for both domains, the other one's too."
  @spec picks(map(), map(), boolean()) :: [{:work | :personal, map() | :automatic}]
  def picks(edit, small, both?) do
    own = if edit.profile, do: edit, else: :automatic
    twin = if both?, do: twin(edit, small)

    for {domain, pick} <- [{edit.domain, own}, {other(edit, small), twin}], pick do
      {domain,
       with(%{} <- pick, do: %{harness: pick.harness, profile: pick.profile, model: edit.model})}
    end
  end

  defp other(edit, small),
    do: Enum.find_value(small.parts, &(&1.domain != edit.domain && &1.domain))

  # Where the other domain runs the pick when it is saved for both: on the same login if that
  # domain may use it, else on the first of the same program that has the model.
  defp twin(%{profile: nil} = edit, small), do: if(other(edit, small), do: :automatic)

  defp twin(edit, small) do
    for(
      %{harness: harness, models: models} = choice <- List.wrap(small.choices[other(edit, small)]),
      harness == edit.harness,
      Enum.any?(models, &(&1.id == edit.model)),
      do: choice
    )
    |> Enum.min_by(&(&1.profile != edit.profile), fn -> nil end)
  end

  attr :small, :map, required: true, doc: "the parts, the choices of each domain and a caption"
  attr :editing, :map, default: nil, doc: "the pick being changed while its sheet is open"
  slot :failure, doc: "the last run's"

  def job_models(assigns) do
    assigns = assign(assigns, :one?, match?([_], assigns.small.parts))

    ~H"""
    <article
      id="job-models"
      class="border-line max-desk:border-t desk:rounded-xl desk:border desk:bg-raised"
    >
      <header class="grid grid-cols-12 items-end gap-x-4 py-3 desk:px-4">
        <h2 class={[
          "col-span-12 text-body font-semibold text-ink",
          if(@one?, do: "desk:col-span-12", else: "desk:col-span-4")
        ]}>
          Which model does what
        </h2>
        <span
          :for={part <- @small.parts}
          :if={!@one?}
          aria-hidden="true"
          class="col-span-4 text-meta font-semibold text-graphite max-desk:hidden"
        >
          {domain_word(part.domain)}
        </span>
      </header>
      <section
        id="job-small"
        aria-labelledby="job-small-name"
        class="grid grid-cols-12 items-start gap-x-4 gap-y-3 border-t border-line py-3 desk:px-4"
      >
        <div class="col-span-12 grid gap-1 desk:col-span-4">
          <h3 id="job-small-name" class="text-body-sm font-semibold text-ink">Small jobs</h3>
          <p id="house-caption" class="text-meta text-pretty text-graphite">{@small.caption}</p>
        </div>
        <div
          :for={part <- @small.parts}
          class={[
            "col-span-12 flex min-w-0 items-start gap-3",
            if(@one?, do: "desk:col-span-8", else: "desk:col-span-4")
          ]}
        >
          <div class="grid min-w-0 flex-1 gap-1">
            <span
              :if={!@one?}
              class="text-meta font-semibold text-graphite desk:sr-only"
            >
              {domain_word(part.domain)}
            </span>
            <.pick
              id={"job-small-#{part.domain}"}
              part={part}
              work_names?={part.domain == :personal and Enum.any?(@small.parts, &runs_work?/1)}
            />
          </div>
          <.button
            id={"job-small-#{part.domain}-change"}
            type="button"
            intent={:secondary}
            size="sm"
            phx-click="house-change"
            phx-value-domain={part.domain}
            aria-label={"Change small jobs for " <> domain_word(part.domain)}
            aria-haspopup="dialog"
            aria-expanded={to_string(@editing != nil and @editing.domain == part.domain)}
          >
            Change
          </.button>
        </div>
        <p
          :if={said = from_before(@small.parts)}
          id="job-small-from-before"
          class="col-span-12 text-meta text-pretty text-ink-2"
        >
          {said}
        </p>
        <div :if={@failure != []} class="col-span-12">
          {render_slot(@failure)}
        </div>
      </section>
      <.sheet_for :if={@editing} small={@small} editing={@editing} one?={@one?} />
    </article>
    """
  end

  defp models(choices, %{harness: harness, profile: profile}),
    do:
      Enum.find_value(choices, [], &(&1.harness == harness && &1.profile == profile && &1.models))

  attr :small, :map, required: true
  attr :editing, :map, required: true
  attr :one?, :boolean, required: true

  # Automatic and the logins of the domain, then the models of the one picked. Both are lists in
  # the sheet, never menus over it, so nothing runs past the sheet's box.
  defp sheet_for(%{editing: editing, small: small} = assigns) do
    assigns =
      assign(assigns,
        part: Enum.find(small.parts, &(&1.domain == editing.domain)),
        other: other(editing, small),
        choices: Enum.sort_by(small.choices[editing.domain], & &1.harness),
        models: models(small.choices[editing.domain], editing),
        twin: twin(editing, small)
      )

    ~H"""
    <.sheet
      id="house-sheet"
      width={:panel}
      desk={:popover}
      anchor={"#job-small-#{@editing.domain}-change"}
      trigger={"#job-small-#{@editing.domain}-change"}
      follow
      close="house-close"
      pad={false}
      class="max-desk:max-h-11/12"
      role="dialog"
      aria-labelledby="house-sheet-title"
    >
      <h2
        id="house-sheet-title"
        class="shrink-0 px-4 pt-1 pb-3 text-body font-semibold text-ink desk:px-3.5 desk:pt-3.5"
      >
        {if @one?, do: "Small jobs", else: "Small jobs, #{domain_word(@editing.domain)}"}
      </h2>
      <div
        id="house-sheet-body"
        class="grid min-h-0 flex-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 desk:max-h-house-picker desk:px-3.5"
      >
        <p
          :if={@editing.was != @part[:seen]}
          id="house-changed"
          class="text-meta font-semibold text-ink-2"
        >
          Changed there since you opened this.
        </p>
        <.radio_list id="house-runs-on" legend="Runs on">
          <.radio_card
            id="house-automatic"
            name="house-runs-on"
            value="automatic"
            label="Automatic"
            description={automatic(@part)}
            checked={@editing.profile == nil}
            in_list
            phx-click="house-automatic"
          />
          <.radio_card
            :for={choice <- @choices}
            id={"house-runs-on-#{choice.harness}-#{choice.profile}"}
            name="house-runs-on"
            value={"#{choice.harness}:#{choice.profile}"}
            checked={
              choice.harness == @editing.harness and @editing.profile != nil and
                Ontic.Runtime.Profiles.same_login?(choice.harness, choice.profile, @editing.profile)
            }
            in_list
            phx-click={
              JS.push("house-profile", value: %{harness: choice.harness, profile: choice.profile})
            }
          >
            <OnticWeb.ThreadComponents.pair
              harness={choice.harness}
              profile={choice.profile}
              account={choice.account}
              domain={choice.domain}
            />
          </.radio_card>
        </.radio_list>
        <.radio_list :if={@models != []} id="house-model" legend="Model">
          <.radio_card
            :for={entry <- @models}
            id={"house-model-" <> entry.id}
            name="house-model"
            value={entry.id}
            label={entry.label}
            checked={entry.id == @editing.model}
            in_list
            phx-click={JS.push("house-model", value: %{model: entry.id})}
          />
        </.radio_list>
      </div>
      <div class="mt-3 flex shrink-0 flex-wrap items-center justify-end gap-2 border-t border-line px-4 pt-3 pb-safe-sheet desk:p-3.5">
        <p :if={is_map(@twin)} id="house-twin" class="w-full text-meta text-pretty text-graphite">
          For both, {domain_word(@other)} runs it on {@twin.account || @twin.profile}.
        </p>
        <.button id="house-cancel" type="button" intent={:tertiary} phx-click="house-close">
          Cancel
        </.button>
        <.button
          :if={@twin}
          id="house-save-both"
          type="button"
          intent={:secondary}
          phx-click="house-save"
          phx-value-both="true"
          phx-disable-with="Saving"
        >
          Save for both
        </.button>
        <.button
          id="house-save"
          type="button"
          intent={:primary}
          phx-click="house-save"
          phx-disable-with="Saving"
        >
          Save
        </.button>
      </div>
    </.sheet>
    """
  end
end
