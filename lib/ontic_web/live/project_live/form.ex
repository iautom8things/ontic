defmodule OnticWeb.ProjectLive.Form do
  @moduledoc """
  The project form behind /projects/new and /projects/:slug/edit
  (ontic.web.project.req.project_form, ontic.web.project.req.form_domain_refusal).
  One schemaless changeset over Name, Short name, Description, Kind,
  Domain, PM, Inside, Working folder and Takes over from. A
  description saved here is the owner's, so Ontic's own model never rewrites
  it (ontic.house.req.sources). Its submit is ready once there is something to save, and
  never with the Work domain on a working folder that holds a personal repo.
  The lead may run on any profile.

  On create, the PM select starts on "Make a new PM" (ontic.web.project.req.inline_pm)
  and has no empty pick. The changeset strips that
  pick from the lead into its `new_pm` flag, so no lookup or write ever
  sees it as an agent id, and the save makes the PM through
  `Ontic.Projects.Lead.ensure/3` once the project exists.
  """
  import Ecto.Changeset

  alias Ontic.{Agents, Projects, Repos}
  alias Ontic.Bw.Boards
  alias Ontic.Projects.{Lead, Project}

  @types %{
    name: :string,
    slug: :string,
    description: :string,
    kind: :string,
    domain: :string,
    lead_agent_id: :string,
    parent_id: :string,
    workdir: :string,
    handover_from: :string,
    new_pm: :boolean
  }
  @fields Map.keys(@types)
  @new_pm "__new_pm__"

  @doc "The form's values for a project, or the empty create form."
  @spec values(Project.t() | nil) :: map()
  def values(nil),
    do: %{
      kind: "unit",
      domain: "work",
      description: "",
      lead_agent_id: "",
      parent_id: "",
      new_pm: true
    }

  def values(%Project{} = p) do
    %{
      name: p.name,
      slug: p.slug,
      description: p.description || "",
      kind: to_string(p.kind),
      domain: to_string(p.domain),
      lead_agent_id: p.lead_agent_id || "",
      parent_id: p.parent_id || "",
      workdir: p.workdir || "",
      handover_from: p.handover_from || "",
      new_pm: false
    }
  end

  @doc """
  The chat agents that can lead `project`. The one that does goes by its leading thread, as on
  the project's page.
  """
  @spec leads(Project.t() | nil) :: [Agents.Agent.t()]
  def leads(project), do: for(a <- Agents.list(), a.kind == :chat, do: lead_named(a, project))

  defp lead_named(%{id: id} = agent, %{lead_agent_id: id} = project),
    do: %{agent | name: Lead.names([project], %{id => agent})[project.id]}

  defp lead_named(agent, _project), do: agent

  @doc "The projects that `project` can be a part of."
  @spec parents(Project.t() | nil) :: [Project.t()]
  def parents(project),
    do: for(p <- Projects.list(as: :owner), is_nil(project) or p.id != project.id, do: p)

  @doc "The Lead agent option that makes a new project manager, offered on create only."
  @spec new_pm_option() :: {String.t(), String.t()}
  def new_pm_option, do: {"Make a new PM", @new_pm}

  @doc "Whether the save makes a new project manager to lead the project."
  @spec create_pm?(Ecto.Changeset.t()) :: boolean()
  def create_pm?(changeset), do: get_field(changeset, :new_pm) == true

  @doc "The value the Lead agent select shows: the new manager pick, else the lead's id."
  @spec lead_value(Ecto.Changeset.t()) :: String.t()
  def lead_value(changeset),
    do: if(create_pm?(changeset), do: @new_pm, else: get_field(changeset, :lead_agent_id) || "")

  @doc """
  The changeset for `params` over the project's values (or the create
  form's). On create, with `follow: true` (the owner has not typed a short
  name), the short name follows the name.
  """
  @spec changeset(Project.t() | nil, map(), keyword()) :: Ecto.Changeset.t()
  def changeset(project, params, opts \\ []) do
    initial = values(project)

    params = new_pm(params, project)

    {initial, @types}
    |> cast(params, @fields, empty_values: [])
    |> follow_name(project, Keyword.get(opts, :follow, false))
    |> validate_required([:name, :slug], message: "Required")
    |> validate_format(:slug, ~r/\A[a-z0-9][a-z0-9-]*\z/,
      message: "Lowercase letters, digits and dashes"
    )
    |> validate_inclusion(:kind, ~w(unit initiative program))
    |> validate_inclusion(:domain, ~w(work personal))
    |> validate_length(:description, max: Project.description_max())
  end

  # The new manager pick never stands as a lead id. On create it, or no pick,
  # sets the flag and leaves no lead; on edit, which does not offer it, it changes
  # nothing. The flag never comes from the params as sent.
  defp new_pm(params, project) do
    params = Map.delete(params, "new_pm")

    case {params, project} do
      {%{"lead_agent_id" => pick}, nil} when pick in [@new_pm, ""] ->
        Map.merge(params, %{"lead_agent_id" => "", "new_pm" => "true"})

      {%{"lead_agent_id" => @new_pm}, _project} ->
        Map.delete(params, "lead_agent_id")

      {%{"lead_agent_id" => _lead}, nil} ->
        Map.put(params, "new_pm", "false")

      _other ->
        params
    end
  end

  defp follow_name(changeset, nil, true),
    do: put_change(changeset, :slug, Project.slugify(get_field(changeset, :name) || "") || "")

  defp follow_name(changeset, _project, _follow), do: changeset

  @doc """
  Why the form may not save the Work domain with its working folder, or
  nil: the folder holds a repo the catalog files as personal and
  `Ontic.Repos.Domain.takes?/4` keeps from work.
  """
  @spec workdir_refusal(Ecto.Changeset.t()) :: String.t() | nil
  def workdir_refusal(changeset) do
    with "work" <- get_field(changeset, :domain),
         path when is_binary(path) and path != "" <- get_field(changeset, :workdir),
         %{domain: :personal, display_name: name} <- Repos.by_path(path),
         false <- begins_work?(path) do
      "This folder holds #{name}, a personal repo. Pick Personal, or another folder."
    else
      _ -> nil
    end
  end

  # The catalog calls a repo without a remote personal, and a work project can begin in one.
  defp begins_work?(path) do
    case Repos.GitMeta.read(path, details: true) do
      {:ok, meta} -> Repos.Domain.takes?(:work, meta.path, meta, Boards.entries())
      _unread -> false
    end
  end

  @doc "Whether the submit is ready: valid, refused by nothing, and with something to save."
  @spec ready?(Project.t() | nil, Ecto.Changeset.t()) :: boolean()
  def ready?(project, changeset) do
    changeset.valid? and
      ready?(project, changeset, workdir_refusal(changeset))
  end

  @doc false
  def ready?(project, changeset, refusal) do
    changeset.valid? and is_nil(refusal) and
      (is_nil(project) or changes(project, changeset) != %{})
  end

  @doc "The attributes an edit changes, as `Ontic.Projects.update/4` takes them."
  @spec changes(Project.t(), Ecto.Changeset.t()) :: map()
  def changes(%Project{} = project, changeset) do
    initial = values(project)

    for field <- [
          :name,
          :slug,
          :handover_from,
          :description,
          :kind,
          :domain,
          :lead_agent_id,
          :parent_id,
          :workdir
        ],
        value <- [get_field(changeset, field)],
        value != Map.get(initial, field, ""),
        into: %{},
        do: {field, attr(field, value)}
  end

  @doc "The attributes a create writes, without the lead, which `Ontic.Projects.create/2` leaves out."
  @spec create_attrs(Ecto.Changeset.t()) :: map()
  def create_attrs(changeset) do
    for field <- [
          :name,
          :slug,
          :description,
          :kind,
          :domain,
          :parent_id,
          :workdir,
          :handover_from
        ],
        value = get_field(changeset, field) || "",
        value != "",
        into: %{},
        do: {field, attr(field, value)}
  end

  defp attr(field, value) when field in [:kind, :domain], do: String.to_existing_atom(value)

  defp attr(field, "")
       when field in [:lead_agent_id, :parent_id, :workdir, :description, :handover_from],
       do: nil

  defp attr(_field, value), do: value
end
