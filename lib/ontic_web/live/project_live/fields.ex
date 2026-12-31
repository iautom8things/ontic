defmodule OnticWeb.ProjectLive.Fields do
  @moduledoc """
  The fields of the project form (ontic.web.project.req.project_form), for a project here and for
  one on a linked machine (ontic.web.project.req.linked_edit).
  """
  use OnticWeb, :html

  attr :form, :map, required: true
  attr :leads, :list, required: true, doc: "the PM's options"
  attr :lead, :string, required: true
  attr :no_lead, :string, default: nil, doc: "the first option when a project may have no PM"
  attr :parents, :list, required: true
  attr :domains, :list, default: ~w(work personal)
  attr :new?, :boolean, default: false
  attr :instance, :string, default: nil, doc: "the linked machine that has the project"
  attr :refusal, :string, default: nil, doc: "why the working folder cannot be saved"
  attr :saved, :map, default: %{}, doc: "the saved values, for a form that LeaveGuard holds"
  slot :pm, doc: "what stands under the PM"

  def fields(assigns) do
    ~H"""
    <.input
      field={@form[:name]}
      id="project-name"
      label="Name"
      autocomplete="off"
      data-saved={@saved[:name]}
    />
    <.input
      field={@form[:slug]}
      id="project-slug"
      label="Short name"
      autocomplete="off"
      data-saved={@saved[:slug]}
    />
    <p class="-mt-1 mb-2 text-meta text-graphite">
      The project's address is /projects/{@form[:slug].value || "short-name"}{if @instance,
        do: " on #{@instance}"}.{if !@new?,
        do: " A new one breaks old links. Files stay where they are."}
    </p>
    <.input
      field={@form[:description]}
      id="project-description"
      type="textarea"
      rows="3"
      label="Description"
      placeholder="What the project is for, in a sentence or two"
      maxlength={Ontic.Projects.Project.description_max()}
      data-saved={@saved[:description]}
    />
    <div class="grid gap-x-4 sm:grid-cols-2">
      <.picker
        field={@form[:kind]}
        id="project-kind"
        label="Kind"
        options={[{"Unit", "unit"}, {"Initiative", "initiative"}, {"Program", "program"}]}
        saved={@saved[:kind]}
      />
      <.picker
        field={@form[:domain]}
        id="project-domain"
        label="Domain"
        options={
          for {_label, d} = option <- [{"Work", "work"}, {"Personal", "personal"}],
              d in @domains,
              do: option
        }
        saved={@saved[:domain]}
      />
    </div>
    <.picker
      field={@form[:lead_agent_id]}
      id="project-lead"
      label="PM"
      prompt={@no_lead}
      value={@lead}
      options={@leads}
      saved={@saved[:lead_agent_id]}
    />
    {render_slot(@pm)}
    <.picker
      field={@form[:parent_id]}
      id="project-parent"
      label="Part of"
      prompt="No parent project"
      options={@parents}
      saved={@saved[:parent_id]}
    />
    <.input
      field={@form[:workdir]}
      id="project-workdir"
      label="Working folder"
      placeholder={"An absolute path on " <> (@instance || "this machine")}
      autocomplete="off"
      data-saved={@saved[:workdir]}
    />
    <.refusal :if={@refusal} id="workdir-refusal" class="-mt-1 mb-2">{@refusal}</.refusal>
    <.input
      field={@form[:handover_from]}
      id="project-handover"
      label="Takes over from"
      placeholder="An old fleet agent, such as triage-chief"
      autocomplete="off"
      data-saved={@saved[:handover_from]}
    />
    <p class="-mt-1 mb-2 text-meta text-graphite">
      Adds a Handover tab for moving this agent's work into Ontic.
    </p>
    """
  end
end
