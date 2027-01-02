defmodule OnticWeb.JobModels do
  @moduledoc """
  "Which model does what" on Profiles and models (ontic.house.req.settings_card): a row for each
  kind of job, with what the owner picked for Work and for Personal. `part/1` is one of those as a
  page shows it, this machine's own or that of a linked one.
  """
  use OnticWeb, :html

  alias Ontic.{House, ImageGen, Logins}
  alias Ontic.Harness.Models

  @type pick :: %{
          harness: atom(),
          profile: String.t(),
          model: String.t(),
          effort: atom() | nil,
          label: String.t(),
          account: String.t() | nil
        }
  @type part :: %{
          job: :start | :small | :ask | :pictures,
          domain: :work | :personal,
          saved: pick() | nil,
          why: String.t() | nil,
          automatic: pick() | nil,
          turned_off?: boolean(),
          from_before?: boolean(),
          agents: %{follow: non_neg_integer(), own: non_neg_integer()} | nil
        }

  @doc "What a page shows of the `setting` of `job`, with how many `agents` follow it."
  @spec part(atom(), House.setting(), map() | nil) :: part()
  def part(job, setting, agents \\ nil) do
    setting
    |> Map.take([:domain, :why, :from_before?, :turned_off?])
    |> Map.merge(%{
      job: job,
      agents: agents,
      saved: shown(job, setting.saved),
      automatic: shown(job, setting.automatic)
    })
  end

  defp shown(_job, nil), do: nil

  defp shown(job, %{harness: harness, profile: profile, model: model} = pick) do
    # A login makes pictures with its program's own model.
    label =
      if job == :pictures,
        do: harness_text(harness),
        else: Models.label(harness, profile, model)

    effort = pick[:effort]

    %{
      harness: harness,
      profile: profile,
      model: model,
      effort: effort,
      label: if(effort, do: "#{label} · #{Models.effort_label(effort)}", else: label),
      account: Logins.name({harness, profile})
    }
  end

  @type row :: %{
          job: :start | :small | :ask | :pictures,
          parts: [part()],
          choices: %{atom() => [map()]}
        }

  @doc "The row of `job`: its `settings`, what `choices_for` offers each domain and the agents of each."
  @spec row(atom(), [House.setting()], (atom() -> [map()]), map()) :: row()
  def row(job, settings, choices_for, agents \\ %{}) do
    none = if job == :start, do: %{follow: 0, own: 0}

    %{
      job: job,
      parts: for(setting <- settings, do: part(job, setting, agents[setting.domain] || none)),
      choices: Map.new(settings, &{&1.domain, choices(job, choices_for.(&1.domain), &1.saved)})
    }
  end

  # The logins of `choices`, each account once, with what each can run.
  defp choices(job, choices, saved) do
    picked = if saved, do: {saved.harness, saved.profile}

    for %{harness: harness, profile: profile} = choice <- Logins.one_each(choices, picked) do
      Map.merge(choice, %{
        account: Logins.name({harness, profile}),
        models: run(job, harness, profile)
      })
    end
  end

  defp run(:pictures, harness, _profile),
    do: [%{id: ImageGen.model(), label: harness_text(harness), efforts: []}]

  defp run(_job, harness, profile) do
    for %{id: id, label: label} <- Models.entries(harness, profile),
        do: %{id: id, label: label, efforts: Models.efforts(harness, profile, id)}
  end

  @doc "What a job is called."
  @spec title(:start | :small | :ask | :pictures) :: String.t()
  def title(:start), do: "New threads and workers"
  def title(:small), do: "Small jobs"
  def title(:ask), do: "Questions on a card"
  def title(:pictures), do: "Pictures"

  @doc "What Automatic runs, in words."
  @spec automatic(part()) :: String.t()
  def automatic(%{job: :start}), do: "Each agent's own model"
  def automatic(%{job: :ask}), do: "The model of the card's agent"
  def automatic(%{automatic: %{} = pick}), do: "#{pick.label} on #{pick.account || pick.profile}"
  def automatic(%{job: :pictures}), do: "No login can make pictures yet"
  def automatic(%{domain: domain}), do: "No Claude login for #{domain}"

  # The jobs that can be Off, with what that means.
  defp off(:small), do: "No model names or describes anything"
  defp off(:pictures), do: "Agents cannot make pictures"
  defp off(_job), do: nil

  attr :id, :string, required: true
  attr :part, :map, required: true
  attr :class, :any, default: nil

  attr :none, :string, default: nil, doc: "why nothing can be picked here"

  attr :work_names?, :boolean,
    default: false,
    doc: "whether the Work model stands in for some of what this domain has no model for"

  @doc "The pick of one domain, or Automatic with what that is now, and why a pick does not run."
  def pick(assigns) do
    ~H"""
    <div id={@id} class={["grid min-w-0 gap-1", @class]}>
      <p class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-body-sm">
        <%= cond do %>
          <% @part.turned_off? -> %>
            <span class="font-semibold text-ink">Off</span>
            <span class="min-w-0 text-graphite">{off(@part.job)}</span>
          <% @part.saved && !@part.why -> %>
            <.saved_pick part={@part} />
          <% true -> %>
            <span class="font-semibold text-ink">Automatic</span>
            <span class="min-w-0 wrap-anywhere text-graphite">{automatic(@part)}</span>
        <% end %>
      </p>
      <p :if={@part.why} id={@id <> "-why"} class="text-meta text-pretty text-ink-2">
        {@part.saved.label} waits. {@part.why}
      </p>
      <p
        :if={@none}
        id={@id <> "-no-login"}
        class="text-meta text-pretty text-graphite"
      >
        {@none}
      </p>
      <p
        :if={@part.agents && !@none}
        id={@id <> "-agents"}
        class="text-meta text-pretty text-graphite"
      >
        {agents(@part)}
      </p>
      <p
        :if={@work_names? and !@part.turned_off? and !@part.automatic and (!@part.saved or @part.why)}
        id={@id <> "-none"}
        class="text-meta text-pretty text-graphite"
      >
        The Work model names threads that run on a work login. Others keep their first words as the title.
      </p>
    </div>
    """
  end

  # The small jobs say it with their Automatic.
  defp nothing(%{job: :small}, _domain), do: nil

  defp nothing(%{job: job, choices: choices}, domain) do
    login = %{ask: "Claude or Codex login", pictures: "Codex or Grok login"}[job] || "login"

    if choices[domain] == [],
      do: "No #{login} here is for #{domain_word(domain)}, so there is none to pick."
  end

  defp agents(%{agents: %{follow: follow, own: own}} = part) do
    runs? = part.saved != nil and !part.why
    who = if follow == 1, do: "1 agent", else: "#{follow} agents"
    does = if follow == 1, do: "follows", else: "follow"
    has = if own == 1, do: "has its own", else: "have their own"

    "#{who} #{if runs?, do: "#{does} this", else: "would follow a pick"}, #{own} #{has}."
  end

  defp runs_work?(part),
    do:
      part.domain == :work and !part.turned_off? and
        ((part.saved != nil and !part.why) or part.automatic != nil)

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

  @automatic %{harness: nil, profile: nil, model: nil, effort: nil, off: false}

  @doc "What the sheet of a job's domain starts with, or nil where `jobs` has none such."
  @spec edit([map()], map()) :: map() | nil
  def edit(jobs, %{"job" => job, "domain" => domain}) do
    with %{} = job <- Enum.find(jobs, &(to_string(&1.job) == job)),
         %{} = part <- Enum.find(job.parts, &(to_string(&1.domain) == domain)) do
      @automatic
      |> Map.merge(Map.take(part.saved || %{}, Map.keys(@automatic)))
      |> Map.merge(%{off: part.turned_off?, job: job.job, domain: part.domain, was: part[:seen]})
    end
  end

  @doc "The job that the open sheet `edit` is of."
  @spec job([map()], map()) :: map()
  def job(jobs, edit), do: Enum.find(jobs, &(&1.job == edit.job))

  @doc "`edit` on the login they tapped, with its model when that one has it too, on Automatic or Off."
  @spec change(map(), map(), map()) :: map()
  def change(edit, small, %{"harness" => harness, "profile" => profile}) do
    case Enum.find(
           small.choices[edit.domain],
           &(to_string(&1.harness) == harness and &1.profile == profile)
         ) do
      %{models: [first | _] = models} = choice ->
        kept = choice.harness == edit.harness && Enum.find(models, &(&1.id == edit.model))
        # Claude's smallest model is enough for the small jobs.
        smallest =
          edit.job == :small && choice.harness == :claude &&
            Enum.find(models, &(&1.id == "haiku"))

        edit = %{edit | harness: choice.harness, profile: choice.profile, off: false}
        on_model(edit, kept || smallest || first)

      _gone ->
        edit
    end
  end

  def change(edit, small, %{"model" => model}) do
    case Enum.find(models(small, edit), &(&1.id == model)) do
      nil -> edit
      model -> on_model(edit, model)
    end
  end

  def change(edit, small, %{"effort" => effort}),
    do: %{edit | effort: Enum.find(efforts(small, edit), &(&1 == effort))}

  def change(%{job: job} = edit, _small, %{"off" => true}) when job in [:small, :pictures],
    do: Map.merge(edit, %{@automatic | off: true})

  def change(edit, _small, _automatic), do: Map.merge(edit, @automatic)

  # An effort stays as long as the model takes it.
  defp on_model(edit, model) do
    effort = if to_string(edit.effort) in model.efforts, do: to_string(edit.effort)
    %{edit | model: model.id, effort: effort}
  end

  defp models(small, %{domain: domain, harness: harness, profile: profile}),
    do:
      Enum.find_value(
        small.choices[domain],
        [],
        &(&1.harness == harness && &1.profile == profile && &1.models)
      )

  # What starts a session takes an effort, the small jobs run at the program's default.
  defp efforts(%{job: :start} = small, edit),
    do: Enum.find_value(models(small, edit), [], &(&1.id == edit.model && &1.efforts))

  defp efforts(_small, _edit), do: []

  @doc "What Save writes: the pick of the open sheet and, for both domains, the other one's too."
  @spec picks(map(), map(), boolean()) :: [{:work | :personal, map() | :automatic | :off}]
  def picks(edit, small, both?) do
    own = if edit.profile, do: edit, else: none(edit)
    twin = if both?, do: twin(edit, small)

    for {domain, pick} <- [{edit.domain, own}, {other(edit, small), twin}], pick do
      {domain,
       with %{} <- pick do
         edit |> Map.take([:model, :effort]) |> Map.merge(Map.take(pick, [:harness, :profile]))
       end}
    end
  end

  defp none(%{off: true}), do: :off
  defp none(_edit), do: :automatic

  defp other(edit, small),
    do: Enum.find_value(small.parts, &(&1.domain != edit.domain && &1.domain))

  # Where the other domain runs the pick when it is saved for both: on the same login if that
  # domain may use it, else on the first of the same program that has the model.
  defp twin(%{profile: nil} = edit, small), do: if(other(edit, small), do: none(edit))

  defp twin(edit, small) do
    for(
      %{harness: harness, models: models} = choice <- List.wrap(small.choices[other(edit, small)]),
      harness == edit.harness,
      Enum.any?(models, &(&1.id == edit.model)),
      do: choice
    )
    |> Enum.min_by(&(&1.profile != edit.profile), fn -> nil end)
  end

  attr :jobs, :list,
    required: true,
    doc: "for each job its parts, the choices of each domain and a caption"

  attr :editing, :map, default: nil, doc: "the pick being changed while its sheet is open"
  slot :failure, doc: "the last run's, of the small jobs"

  def job_models(assigns) do
    assigns = assign(assigns, :domains, Enum.map(hd(assigns.jobs).parts, & &1.domain))

    ~H"""
    <article
      id="job-models"
      class="border-line max-desk:border-t desk:rounded-xl desk:border desk:bg-raised"
    >
      <header class="grid grid-cols-12 items-end gap-x-4 py-3 desk:px-4">
        <h2 class={[
          "col-span-12 text-body font-semibold text-ink",
          if(one?(@domains), do: "desk:col-span-12", else: "desk:col-span-4")
        ]}>
          Which model does what
        </h2>
        <span
          :for={domain <- @domains}
          :if={!one?(@domains)}
          aria-hidden="true"
          class="col-span-4 text-meta font-semibold text-graphite max-desk:hidden"
        >
          {domain_word(domain)}
        </span>
      </header>
      <.job_row :for={job <- @jobs} job={job} editing={@editing} one?={one?(@domains)}>
        <:failure :if={job.job == :small and @failure != []}>{render_slot(@failure)}</:failure>
      </.job_row>
      <.sheet_for
        :if={@editing}
        small={job(@jobs, @editing)}
        editing={@editing}
        one?={one?(@domains)}
      />
    </article>
    """
  end

  attr :part, :map, required: true

  defp saved_pick(assigns) do
    ~H"""
    <span class="flex min-w-0 items-start gap-2">
      <.harness_mark harness={@part.saved.harness} class="mt-0.5 size-4 shrink-0" />
      <span class="min-w-0 font-semibold wrap-anywhere text-ink">{@part.saved.label}</span>
    </span>
    <.profile_tag
      profile={@part.saved.profile}
      account={@part.saved.account}
      domain={@part.domain}
    />
    """
  end

  defp one?(domains), do: match?([_], domains)

  attr :agent, :map, required: true
  attr :parts, :list, required: true, doc: "the pick of each domain it starts something in"

  @doc "On an agent's page: whether what it starts follows the pick, and one tap to change that."
  def follows(assigns) do
    assigns = assign(assigns, :runs, Enum.filter(assigns.parts, &(&1.saved && !&1.why)))

    ~H"""
    <div
      id="agent-follows"
      class="mb-4 flex flex-wrap items-start justify-between gap-x-4 gap-y-2 border-b border-line pb-4"
    >
      <div class="grid min-w-0 flex-1 basis-60 gap-1 text-body-sm text-pretty">
        <p :if={!@agent.follows_pick} class="text-ink">
          Has its own model. It does not follow <.picks_link />.
        </p>
        <p :if={@agent.follows_pick} class="text-ink">
          Follows <.picks_link />{if @runs == [], do: ".", else: ":"}
        </p>
        <p
          :for={part <- @runs}
          :if={@agent.follows_pick}
          class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1"
        >
          <.saved_pick part={part} />
        </p>
        <p :if={@agent.follows_pick} class="text-meta text-graphite">
          {cond do
            @runs == [] ->
              "No model is picked there, so the one below counts."

            length(@runs) < length(@parts) ->
              "For #{unpicked(@parts, @runs)} the model below counts. A change there gives it its own."

            true ->
              "The model below counts only without a pick. A change there gives it its own."
          end}
        </p>
      </div>
      <.button
        id="agent-follow"
        type="button"
        intent={:secondary}
        size="sm"
        phx-click={JS.push("follow", value: %{on: to_string(!@agent.follows_pick)})}
      >
        {if @agent.follows_pick, do: "Use its own model", else: "Follow"}
      </.button>
    </div>
    """
  end

  defp unpicked(parts, runs), do: Enum.map_join(parts -- runs, " and ", &domain_word(&1.domain))

  defp picks_link(assigns) do
    ~H"""
    <.link
      phx-no-format
      navigate="/instances?tab=profiles#job-models"
      class="underline decoration-line-strong underline-offset-2 hover:decoration-ink"
    >New threads and workers</.link>
    """
  end

  attr :job, :map, required: true
  attr :editing, :map, required: true
  attr :one?, :boolean, required: true
  slot :failure

  defp job_row(assigns) do
    assigns = assign(assigns, :id, "job-#{assigns.job.job}")

    ~H"""
    <section
      id={@id}
      aria-labelledby={@id <> "-name"}
      class="grid grid-cols-12 items-start gap-x-4 gap-y-3 border-t border-line py-3 desk:px-4"
    >
      <div class="col-span-12 grid gap-1 desk:col-span-4">
        <h3 id={@id <> "-name"} class="text-body-sm font-semibold text-ink">{title(@job.job)}</h3>
        <p id={@id <> "-caption"} class="text-meta text-pretty text-graphite">{@job.caption}</p>
      </div>
      <div
        :for={part <- @job.parts}
        class={[
          "col-span-12 flex min-w-0 items-start gap-3",
          if(@one?, do: "desk:col-span-8", else: "desk:col-span-4")
        ]}
      >
        <div class="grid min-w-0 flex-1 gap-1">
          <span :if={!@one?} class="text-meta font-semibold text-graphite desk:sr-only">
            {domain_word(part.domain)}
          </span>
          <.pick
            id={"#{@id}-#{part.domain}"}
            part={part}
            none={nothing(@job, part.domain)}
            work_names?={
              @job.job == :small and part.domain == :personal and
                Enum.any?(@job.parts, &runs_work?/1)
            }
          />
        </div>
        <.button
          id={"#{@id}-#{part.domain}-change"}
          type="button"
          intent={:secondary}
          size="sm"
          phx-click="house-change"
          phx-value-job={@job.job}
          phx-value-domain={part.domain}
          aria-label={"Change #{String.downcase(title(@job.job))} for #{domain_word(part.domain)}"}
          aria-haspopup="dialog"
          aria-expanded={
            to_string(@editing != nil and {@editing.job, @editing.domain} == {@job.job, part.domain})
          }
        >
          Change
        </.button>
      </div>
      <p
        :if={said = from_before(@job.parts)}
        id={@id <> "-from-before"}
        class="col-span-12 text-meta text-pretty text-ink-2"
      >
        {said}
      </p>
      <div :if={@failure != []} class="col-span-12">{render_slot(@failure)}</div>
    </section>
    """
  end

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
        models: if(small.job == :pictures, do: [], else: models(small, editing)),
        efforts: efforts(small, editing),
        name: title(small.job),
        none: nothing(small, editing.domain),
        twin: twin(editing, small)
      )

    ~H"""
    <.sheet
      id="house-sheet"
      width={:panel}
      desk={:popover}
      anchor={"#job-#{@editing.job}-#{@editing.domain}-change"}
      trigger={"#job-#{@editing.job}-#{@editing.domain}-change"}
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
        {if @one?, do: @name, else: "#{@name}, #{domain_word(@editing.domain)}"}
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
            checked={@editing.profile == nil and !@editing.off}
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
          <.radio_card
            :if={off(@editing.job)}
            id="house-off"
            name="house-runs-on"
            value="off"
            label="Off"
            description={off(@editing.job)}
            checked={@editing.off}
            in_list
            phx-click={JS.push("house-off", value: %{off: true})}
          />
        </.radio_list>
        <p :if={@none} id="house-no-login" class="text-meta text-pretty text-graphite">{@none}</p>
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
        <.radio_list :if={@efforts != []} id="house-effort" legend="Effort">
          <.radio_card
            :for={level <- [nil | @efforts]}
            id={"house-effort-#{level || "default"}"}
            name="house-effort"
            value={level || "default"}
            label={Models.effort_label(level)}
            checked={to_string(level) == to_string(@editing.effort)}
            in_list
            phx-click={JS.push("house-effort", value: %{effort: level})}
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
