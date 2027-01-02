defmodule OnticWeb.NewProjectLive.Wizard do
  @moduledoc """
  What the owner has picked and typed for a new project (ontic.web.project.req.new_project), and what
  follows from it. `OnticWeb.NewProjectLive` reads folders, asks machines and writes.

  The folder fills in the name, the short name and the domain until the owner sets them. A folder of
  another domain sets the domain again, and one that no rule places leaves it open, so the owner is asked.
  """
  alias Ontic.Projects.{Project, Repository}
  alias Ontic.Repos.{Browser, GitMeta}
  alias OnticWeb.ProjectLive.Form

  @modes ~w(existing new none)
  @pms ~w(new agent none)
  @kinds ~w(unit initiative program)

  @typedoc "A folder on a machine, as the owner picked it."
  @type pick :: %{machine: String.t(), entry: Browser.entry()}

  @typedoc "The folder that the project gets. `key` names a repository that other machines can have."
  @type source :: %{
          machine: String.t(),
          here?: boolean(),
          path: String.t(),
          shown: String.t(),
          name: String.t(),
          git?: boolean(),
          bw?: boolean(),
          spec?: boolean(),
          domain: Browser.domain() | nil,
          key: String.t() | nil,
          new?: boolean()
        }

  @enforce_keys [:here]
  defstruct here: nil,
            step: 1,
            mode: "existing",
            q: "",
            repos: nil,
            all?: false,
            # The folder at the path in q, or why there is none.
            typed: nil,
            picked: nil,
            # Where a new folder goes, with the names that are taken there.
            parent: nil,
            folder: "",
            git?: true,
            bw?: false,
            fields: %{},
            touched: MapSet.new(),
            address?: false,
            pm: "new",
            agent: nil,
            host: nil,
            ticks: %{},
            # What follows from the above.
            form: nil,
            source: nil,
            refusal: nil,
            holder: nil

  @type t :: %__MODULE__{}

  @doc "A wizard on the machine `here`, with nothing picked."
  @spec new(String.t()) :: t()
  def new(here), do: settle(%__MODULE__{here: here})

  ## What the owner does

  @doc "Takes the fields of the form as they stand. `target` is the one that changed."
  @spec typed(t(), map(), [String.t()]) :: t()
  def typed(wizard, params, target \\ []) do
    fields =
      Map.take(params["project"] || %{}, ~w(name slug description domain parent_id handover_from))

    settle(%{
      wizard
      | mode: one_of(params["mode"], @modes, wizard.mode),
        q: params["q"] || wizard.q,
        picked: picked(wizard, params["source"]),
        folder: params["folder"] || wizard.folder,
        fields: Map.merge(wizard.fields, fields),
        touched: touch(wizard.touched, target, fields),
        pm: one_of(params["pm"], @pms, wizard.pm),
        agent: params["agent"] || wizard.agent,
        host: params["host"] || wizard.host
    })
  end

  defp one_of(value, allowed, kept), do: if(value in allowed, do: value, else: kept)

  # A name or a short name that was cleared follows again.
  defp touch(touched, ["project", field], fields) when field in ~w(name slug domain) do
    if fields[field] in [nil, ""],
      do: MapSet.delete(touched, field),
      else: MapSet.put(touched, field)
  end

  defp touch(touched, _other, _fields), do: touched

  defp picked(wizard, nil), do: wizard.picked

  defp picked(wizard, value) do
    found = Enum.find(rows(wizard), &(row_value(&1) == value and not &1.entry.already_in_ontic?))
    found || wizard.picked
  end

  @doc "Sets the fields that are no text, such as a switch, and works out the rest."
  @spec put(t(), keyword() | map()) :: t()
  def put(wizard, changes), do: wizard |> struct!(changes) |> settle()

  @doc "Takes the folder that the folder picker gave."
  @spec pick(t(), :source | :parent, pick(), [String.t()]) :: t()
  def pick(wizard, :source, pick, _names), do: put(wizard, picked: pick, mode: "existing", q: "")

  def pick(wizard, :parent, pick, names),
    do: put(wizard, parent: Map.put(pick, :names, names), mode: "new")

  @doc "Sets the kind of the project."
  @spec kind(t(), String.t()) :: t()
  def kind(wizard, kind) when kind in @kinds,
    do: put(wizard, fields: Map.put(wizard.fields, "kind", kind))

  def kind(wizard, _unknown), do: wizard

  @doc "Goes to `step` when all before it is done."
  @spec go(t(), integer()) :: t()
  def go(wizard, step) do
    if reach?(wizard, step), do: %{wizard | step: step, address?: false}, else: wizard
  end

  ## What follows

  defp settle(wizard) do
    source = source(wizard)
    touched = touched(wizard, source)
    fields = follow(wizard.fields, source, touched)
    changeset = Form.changeset(nil, Map.merge(fields, folder(source)))

    %{
      wizard
      | source: source,
        touched: touched,
        fields: fields,
        form: changeset,
        refusal: refusal(changeset, source),
        holder: holder(fields["slug"] || "", wizard.holder)
    }
  end

  # A picked domain was meant for the folder of that moment, so a folder of another one asks anew.
  defp touched(%{source: before, touched: touched}, source) do
    if (before && before.domain) == (source && source.domain),
      do: touched,
      else: MapSet.delete(touched, "domain")
  end

  defp follow(fields, source, touched) do
    fields =
      if "name" in touched,
        do: fields,
        else: Map.put(fields, "name", if(source, do: source.name, else: ""))

    fields =
      if "slug" in touched,
        do: fields,
        else: Map.put(fields, "slug", Project.slugify(fields["name"] || "") || "")

    if "domain" in touched,
      do: fields,
      else: Map.put(fields, "domain", to_string(source && source.domain))
  end

  # A folder on a linked machine is no folder here. There its repository says which one it is.
  defp folder(%{here?: true, new?: false, path: path}), do: %{"workdir" => path}
  defp folder(_none_new_or_there), do: %{"workdir" => ""}

  # The project that has the short name already, read once for each short name.
  defp holder(slug, {slug, _project} = known), do: known
  defp holder("", _before), do: {"", nil}
  defp holder(slug, _before), do: {slug, Ontic.Projects.get_by_slug(slug, as: :owner)}

  defp refusal(changeset, source) do
    work? = Ecto.Changeset.get_field(changeset, :domain) == "work"

    cond do
      work? and source != nil and source.git? and source.domain == :personal and source.new? ->
        "A repo in this folder is personal. Pick Personal, or another folder."

      work? and source != nil and source.git? and source.domain == :personal ->
        "This folder holds #{Path.basename(source.path)}, a personal repo. Pick Personal, or another folder."

      true ->
        Form.workdir_refusal(changeset)
    end
  end

  defp source(%{mode: "existing", picked: %{machine: machine, entry: entry}} = wizard) do
    %{
      machine: machine,
      here?: machine == wizard.here,
      path: entry.path,
      shown: entry.display_path,
      name: title(entry.path),
      git?: entry.git?,
      bw?: entry.bw?,
      spec?: entry.spec?,
      domain: entry.domain,
      key: key(entry),
      new?: false
    }
  end

  defp source(%{mode: "new", parent: %{machine: machine, entry: parent}} = wizard) do
    with name when name != "" <- folder_name(wizard) do
      %{
        machine: machine,
        here?: machine == wizard.here,
        path: Path.join(parent.path, name),
        shown: Path.join(parent.display_path, name),
        name: title(name),
        git?: wizard.git?,
        bw?: wizard.git? and wizard.bw?,
        spec?: false,
        domain: parent.domain,
        key: nil,
        new?: true
      }
    else
      "" -> nil
    end
  end

  defp source(_nothing_picked), do: nil

  @doc "The repository of a folder by the name that all machines have for it, or nil."
  @spec key(Browser.entry()) :: String.t() | nil
  def key(%{remote: remote}) when is_binary(remote) do
    key = GitMeta.repo_key(remote)
    if Repository.shared?(key), do: key
  end

  def key(_no_remote), do: nil

  @doc "The name of the new folder as it is made, with no blanks in it."
  @spec folder_name(t()) :: String.t()
  def folder_name(wizard), do: wizard.folder |> String.trim() |> String.replace(~r/\s+/, "-")

  @doc "A folder's name as a project's: loom-cli reads Loom cli."
  @spec title(String.t()) :: String.t()
  def title(path) do
    case path |> Path.basename() |> String.replace(~r/[-_\s]+/, " ") |> String.trim() do
      "" -> ""
      name -> String.upcase(String.first(name)) <> String.slice(name, 1..-1//1)
    end
  end

  @doc "Why the new folder cannot have this name, or nil."
  @spec folder_error(t()) :: String.t() | nil
  def folder_error(%{mode: "new", parent: %{names: names}} = wizard) do
    name = folder_name(wizard)

    cond do
      name =~ ~r"[/\\~]" ->
        "A folder name holds no slash and no ~."

      String.starts_with?(name, ".") ->
        "A folder name cannot start with a dot."

      String.downcase(name) in Enum.map(names, &String.downcase/1) ->
        "#{name} is there already. Take another name, or pick it under Existing folder."

      true ->
        nil
    end
  end

  def folder_error(_no_new_folder), do: nil

  @doc "Why the address cannot be used, or nil."
  @spec address_error(t()) :: String.t() | nil
  def address_error(%{holder: {_slug, %{name: name}}}),
    do: "#{name} has this address already. Pick another one."

  def address_error(%{form: form, fields: %{"slug" => slug}}) when slug != "" do
    with {message, _opts} <- form.errors[:slug], do: message
  end

  def address_error(_no_name), do: nil

  @doc "Why the owner cannot go on from `step`, in a few words, or nil."
  @spec blocked(t(), 1..3) :: String.t() | nil
  def blocked(%{mode: "existing", source: nil}, 1), do: "Pick a folder to continue"
  def blocked(%{mode: "new", parent: nil}, 1), do: "Pick a parent folder to continue"
  def blocked(%{mode: "new", source: nil}, 1), do: "Name the folder to continue"
  def blocked(wizard, 1), do: if(folder_error(wizard), do: "Take another folder name")

  def blocked(%{fields: fields} = wizard, 2) do
    cond do
      String.trim(fields["name"] || "") == "" -> "Name the project to continue"
      address_error(wizard) || fields["slug"] == "" -> "Change the address to continue"
      fields["domain"] == "" -> "Pick a domain to continue"
      wizard.refusal -> "Work needs another folder"
      not wizard.form.valid? -> "Shorten the description to continue"
      true -> nil
    end
  end

  def blocked(%{pm: "agent", agent: agent}, 3) when agent in [nil, ""],
    do: "Pick an agent to continue"

  def blocked(_wizard, 3), do: nil

  @doc "Whether the owner can go to `step`."
  @spec reach?(t(), integer()) :: boolean()
  def reach?(wizard, step) when step in 1..3,
    do: Enum.all?(1..3, &(&1 >= step or blocked(wizard, &1) == nil))

  def reach?(_wizard, _none), do: false

  ## What it makes

  @doc "The domain that is picked, or nil."
  @spec domain(t()) :: Browser.domain() | nil
  def domain(%{fields: %{"domain" => "work"}}), do: :work
  def domain(%{fields: %{"domain" => "personal"}}), do: :personal
  def domain(_open), do: nil

  @doc "What `Ontic.Projects.create/2` takes, or nil while something is missing."
  @spec attrs(t()) :: map() | nil
  def attrs(wizard) do
    if reach?(wizard, 3),
      do: Map.merge(Form.create_attrs(wizard.form), place(wizard.source))
  end

  defp place(%{here?: true, path: path}), do: %{workdir: path}
  defp place(%{key: "" <> _ = key}), do: %{repo_key: key}
  defp place(_none_or_only_there), do: %{}

  @doc "The name of the PM that is made, as `Ontic.Projects.Lead` gives it."
  @spec pm_name(t()) :: String.t()
  def pm_name(%{fields: fields}) do
    case String.trim(fields["name"] || "") do
      "" -> "Project PM"
      name -> String.slice(name, 0, 57) <> " PM"
    end
  end

  ## The list of repos

  @doc """
  The folders to pick from: the one at a typed path, or the repos that match, with the picked one on
  top when it is none of them.
  """
  @spec rows(t()) :: [pick()]
  def rows(%{repos: nil}), do: []

  def rows(%{q: q, typed: typed} = wizard) do
    if path?(q) do
      with(%{entry: _entry} <- typed, do: [typed], else: (_none -> []))
    else
      words = q |> String.downcase() |> String.split()
      rows = for(entry <- wizard.repos, do: %{machine: wizard.here, entry: entry})
      known? = wizard.picked == nil or Enum.any?(rows, &same?(&1, wizard.picked))
      rows = if known?, do: rows, else: [wizard.picked | rows]
      Enum.filter(rows, &matches?(&1.entry, words))
    end
  end

  defp matches?(entry, words) do
    text = String.downcase("#{title(entry.path)} #{entry.display_path} #{entry.domain}")
    Enum.all?(words, &String.contains?(text, &1))
  end

  @doc "Whether the filter holds a path."
  @spec path?(String.t()) :: boolean()
  def path?(q), do: q |> String.trim_leading() |> String.starts_with?(["/", "~"])

  @doc "Whether two picks are one folder."
  @spec same?(pick() | nil, pick() | nil) :: boolean()
  def same?(%{machine: machine, entry: %{path: path}}, %{machine: machine, entry: %{path: path}}),
    do: true

  def same?(_one, _other), do: false

  @doc "What the radio of a row sends."
  @spec row_value(pick()) :: String.t()
  def row_value(%{machine: machine, entry: entry}), do: machine <> ":" <> entry.path
end
