defmodule OnticWeb.ProjectLive.Form do
  @moduledoc """
  The project form behind /projects/new and /projects/:slug/edit
  (ontic.web.project.req.project_form, ontic.web.project.req.form_domain_refusal).
  One schemaless changeset over Name, Short name, Description, Kind,
  Domain, Lead agent, Inside, Working folder and Takes over from. A
  description saved here is the owner's, so Ontic's own model never rewrites
  it (ontic.house.req.sources). On edit, Short name and Takes
  over from are read only: the form keeps the project's values whatever the
  params say. Its submit is ready once there is something to save, and
  never with the Work domain on a working folder that holds a personal repo.
  The lead may run on any profile.

  On create, the Lead agent select also offers "Create a new project
  manager" (ontic.web.project.req.inline_pm). The changeset strips that
  pick from the lead into its `new_pm` flag, so no lookup or write ever
  sees it as an agent id, and the save makes the PM through
  `Ontic.Projects.Lead.ensure/3` once the project exists.
  """
  import Ecto.Changeset

  alias Ontic.Repos
  alias Ontic.Projects.Project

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
  @read_only_on_edit [:slug, :handover_from]

  @doc "The form's values for a project, or the empty create form."
  @spec values(Project.t() | nil) :: map()
  def values(nil),
    do: %{
      kind: "unit",
      domain: "work",
      description: "",
      lead_agent_id: "",
      parent_id: "",
      new_pm: false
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

  @doc "The Lead agent option that makes a new project manager, offered on create only."
  @spec new_pm_option() :: {String.t(), String.t()}
  def new_pm_option, do: {"Create a new project manager", @new_pm}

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

    params =
      if project, do: Map.drop(params, Enum.map(@read_only_on_edit, &to_string/1)), else: params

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

  # The new manager pick never stands as a lead id. On create it sets the
  # flag and leaves no lead; on edit, which does not offer it, it changes
  # nothing. The flag never comes from the params as sent.
  defp new_pm(params, project) do
    params = Map.delete(params, "new_pm")

    case {params, project} do
      {%{"lead_agent_id" => @new_pm}, nil} ->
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
  nil: the folder holds a repo the catalog files as personal.
  """
  @spec workdir_refusal(Ecto.Changeset.t()) :: String.t() | nil
  def workdir_refusal(changeset) do
    with "work" <- get_field(changeset, :domain),
         path when is_binary(path) and path != "" <- get_field(changeset, :workdir),
         %{domain: :personal, display_name: name} <- Repos.by_path(path) do
      "This folder holds #{name}, a personal repo. Pick Personal, or another folder."
    else
      _ -> nil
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

  defp attr(field, "") when field in [:lead_agent_id, :parent_id, :workdir, :description],
    do: nil

  defp attr(_field, value), do: value
end
