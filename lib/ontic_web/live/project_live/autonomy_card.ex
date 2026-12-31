defmodule OnticWeb.ProjectLive.AutonomyCard do
  @moduledoc """
  What the agents of a project may do without asking, on the project's Overview: one switch each,
  and the Slack channels and Jira projects they may use. The page of a project here and that of
  one on a linked machine (`OnticWeb.ProjectLive.LinkedAutonomy`) draw it.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]

  alias Ontic.Autonomy

  @autonomy_boolean_keys Autonomy.boolean_keys()

  @autonomy_groups [
    {"Slack",
     [
       {"slack_reply", "Reply in Slack threads"},
       {"slack_post", "Post top-level Slack messages"},
       {"slack_react_mark", "Add reactions and mark read"}
     ]},
    {"Jira",
     [
       {"jira_comment", "Comment on Jira issues"},
       {"jira_transition", "Transition Jira issues"},
       {"jira_edit", "Create and edit Jira issues"}
     ]},
    {"Coordination",
     [
       {"cross_domain", "Cross domains without asking"},
       {"linked_messages", nil},
       {"routines_auto", "Start routines and commands without asking"},
       {"outside_agents", "Run outside agent CLIs in guarded mode"}
     ]}
  ]

  attr :settings, :map,
    required: true,
    doc: "`Ontic.Autonomy.effective/2`, without what is not shown"

  attr :domain, :atom, required: true, doc: "the project's"
  attr :error, :string, default: nil
  attr :writes?, :boolean, default: true, doc: "whether they can be changed from here"
  attr :saving?, :boolean, default: false
  attr :typed, :map, default: nil, doc: "the two lists as typed, while they are not saved"
  attr :instance, :string, default: nil, doc: "the machine of the project, when it is another one"

  slot :note, doc: "why they cannot be changed from here"

  def card(assigns) do
    eff = assigns.settings
    active_autonomy = Enum.count(@autonomy_boolean_keys, &(eff[&1] == true))

    groups =
      for {title, items} <- @autonomy_groups,
          items = Enum.filter(items, fn {key, _label} -> is_map_key(eff, key) end),
          items != [],
          do: {title, items}

    kept = Map.new(~w(slack_channels jira_projects), &{&1, Enum.join(eff[&1] || [], ", ")})
    allowlist_form = to_form(Map.merge(kept, assigns.typed || %{}), as: :autonomy)

    assigns =
      assign(assigns,
        eff: eff,
        active_autonomy: active_autonomy,
        # The domain of the links that keep this project out.
        other: if(assigns.domain == :work, do: :personal, else: :work),
        groups: groups,
        kept: kept,
        allowlist_form: allowlist_form
      )

    ~H"""
    <section
      id="project-autonomy"
      aria-labelledby="project-autonomy-h"
      class="mb-6 scroll-mt-16 rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
    >
      <div class="mb-3 flex flex-wrap items-center justify-between gap-2">
        <h2 id="project-autonomy-h" class="text-body font-semibold tracking-snug text-ink">
          Autonomy
        </h2>
        <div class="flex items-center gap-2">
          <%= if @active_autonomy > 0 do %>
            <.lamp id="project-autonomy-active" kind="live" variant={:pill}>
              Autonomy active
            </.lamp>
            <.badge id="project-autonomy-count" tone={:quiet}>{@active_autonomy}</.badge>
          <% else %>
            <.lamp id="project-autonomy-quiet" kind="quiet" variant={:text}>Drafts only</.lamp>
          <% end %>
        </div>
      </div>

      <.refusal :if={@error} id="project-autonomy-error" class="mb-3">{@error}</.refusal>
      <p :if={@note != []} id="project-autonomy-note" class="mb-3 text-body-sm text-graphite">
        {render_slot(@note)}
      </p>

      <div class="grid gap-5">
        <div :for={{group_title, items} <- @groups}>
          <h3 class="mb-1.5 text-meta font-semibold text-graphite">{group_title}</h3>
          <ul class="divide-y divide-line">
            <li :for={{key, label} <- items} class="flex items-center justify-between gap-4 py-2">
              <span class="min-w-0 flex-1 text-body-sm text-ink">
                {label || Autonomy.link_label(@other)}
                <span :if={key == "linked_messages"} class="block text-meta text-graphite">
                  A linked machine that is only for {@other} then shows this project, its PM, its threads and its workers.
                  People and agents there read these threads and write to them.
                  You can answer its questions and approvals there.
                  Pictures and files you attach to a message can be opened on both machines.
                  How much a machine gets, you choose in its link: messages alone, also changed files and council rooms, or all of the project and work in it.
                  With messages alone, starting workers, tickets, memory and all other files stay closed.
                  Everything written in these threads can be read there, also what it says about other projects.
                </span>
              </span>
              <.switch
                id={"project-autonomy-" <> key}
                on={@eff[key] == true}
                disabled={@saving? or !@writes?}
                label={label || Autonomy.link_label(@other)}
                phx-click="toggle-project-autonomy"
                phx-value-key={key}
              />
            </li>
          </ul>
        </div>
      </div>

      <.form
        for={@allowlist_form}
        id="project-autonomy-allowlists"
        phx-submit="save-project-autonomy-allowlists"
        class="mt-4 grid gap-3 border-t border-line pt-4 sm:grid-cols-2"
      >
        <div>
          <.input
            id="project-autonomy-slack-channels"
            field={@allowlist_form[:slack_channels]}
            label="Slack channel IDs"
            placeholder="Blank allows any channel"
            autocomplete="off"
            readonly={!@writes?}
          />
          <.kept_there :if={@typed && @error} key="slack_channels" {assigns} />
        </div>
        <div>
          <.input
            id="project-autonomy-jira-projects"
            field={@allowlist_form[:jira_projects]}
            label="Jira project keys"
            placeholder="Blank allows any project"
            autocomplete="off"
            readonly={!@writes?}
          />
          <.kept_there :if={@typed && @error} key="jira_projects" {assigns} />
        </div>
        <div :if={@writes?} class="flex items-center justify-end sm:col-span-2">
          <.button
            id="project-autonomy-save-allowlists"
            type="submit"
            intent={:secondary}
            size="sm"
            disabled={@saving?}
            phx-disable-with="Saving"
          >
            Save allowlists
          </.button>
        </div>
      </.form>
    </section>
    """
  end

  # What the machine has, under a field with something else typed in it.
  defp kept_there(assigns) do
    ~H"""
    <p
      :if={@typed[@key] != @kept[@key]}
      id={"project-autonomy-kept-" <> @key}
      class="mt-1 text-meta text-graphite"
    >
      On {@instance} now: {if @kept[@key] == "", do: "any", else: @kept[@key]}
    </p>
    """
  end

  @doc "The two lists of the form as they are kept."
  @spec allowlists(map()) :: %{String.t() => [String.t()]}
  def allowlists(params) do
    %{
      "slack_channels" => parse_allowlist(params["slack_channels"]),
      "jira_projects" => parse_allowlist(params["jira_projects"])
    }
  end

  defp parse_allowlist(raw) when is_binary(raw) do
    raw
    |> String.split(~r/[\s,]+/, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp parse_allowlist(_other), do: []
end
