defmodule OnticWeb.AskArtifact do
  @moduledoc """
  What `OnticWeb.AskSheet` asks about an artifact, and who answers: the thread that made it,
  here or on a linked machine, or a new thread in its project once that thread is gone or
  archived.

  `receiver/1` reads both when the window opens, so the window names the thread before a
  question goes out. The question stays in the artifact's domain: a thread of the other one
  never gets it, and neither does a machine whose link does not serve that domain.
  """
  alias Ontic.{Artifacts, Projects, Stamp}
  alias Ontic.Fleet.Store
  alias OnticWeb.AskSheet
  alias OnticWeb.ThreadLive.Thread

  @inside "artifact-inside"

  @doc "The DOM id of what an open artifact shows, when it has text that can be named."
  @spec inside() :: String.t()
  def inside, do: @inside

  @doc """
  The subject for `row`, or nil when no thread and no project is left to ask. For an open one
  `shows` is `:text` when it has text that can be named, so that the parts in view go along, else `:closed`.
  """
  @spec subject(Artifacts.row(), :text | :closed | nil) :: map() | nil
  def subject(row, shows \\ nil) do
    thread = row[:thread]

    if thread || row[:project_id] do
      %{
        about: "artifact " <> row.name,
        link: row[:url] || row[:path],
        hint: "What is this for?",
        facts:
          ["Kind: " <> String.capitalize(Artifacts.kind(row)), "Made: " <> Stamp.exact(row.at)] ++
            if(row[:url] && row[:path], do: ["File: " <> row.path], else: []),
        inside: shows && @inside,
        goes: goes(shows),
        artifact: %{
          name: thread && thread.name,
          path: thread && thread.path,
          archived: (thread && thread[:archived]) == true,
          instance: row[:instance],
          domain: row[:domain],
          project: row[:project_id] || (thread && (thread[:project] || thread[:project_id]))
        }
      }
    end
  end

  defp goes(:text), do: "Its link, its time and the text in view go along."
  defp goes(:closed), do: "Its link and its time go along."
  defp goes(nil), do: nil

  @doc """
  Who answers for the artifact a subject names, as the window keeps it. Without a `slug` a new
  thread starts in `project`. `goes` says so in the window.
  """
  @spec receiver(map() | nil) :: map() | nil
  def receiver(%{"instance" => machine} = artifact) when is_binary(machine) do
    cond do
      not served?(machine, artifact["domain"]) ->
        nobody(
          "The link to #{machine} does not carry this artifact, so nobody there can be asked."
        )

      to = artifact["archived"] != true && named(artifact) ->
        to

      true ->
        new(artifact["project"], artifact["project"], artifact["domain"])
        |> Map.put("instance", machine)
    end
  end

  def receiver(%{"domain" => domain} = artifact) do
    to = named(artifact)

    if to && stands?(Thread.load(to["slug"]), domain) do
      to
    else
      case artifact["project"] && Projects.get(artifact["project"], as: :owner) do
        %{archived_at: nil, slug: slug, name: name} = project ->
          if to_string(project.domain) == domain, do: new(slug, name, domain), else: nobody()

        _none ->
          nobody()
      end
    end
  end

  def receiver(_none), do: nil

  defp named(%{"path" => path, "name" => name}) when is_binary(path) and is_binary(name) do
    with %{} = to <- AskSheet.receiver(name, path),
         do: Map.new(to, fn {key, value} -> {to_string(key), value} end)
  end

  defp named(_none), do: nil

  # A message brings an archived thread back, so an archived one is not asked.
  defp stands?(%Thread{record: %{archived_at: at}}, _domain) when at != nil, do: false
  defp stands?(%Thread{agent: %{archived_at: at}}, _domain) when at != nil, do: false
  defp stands?(%Thread{} = thread, domain), do: to_string(domain_of(thread)) == domain
  defp stands?(nil, _domain), do: false

  # A thread in a personal project is personal, whatever login it runs on.
  defp domain_of(%Thread{project: %{domain: :personal}}), do: :personal
  defp domain_of(%Thread{} = thread), do: Thread.domain(thread)

  # One without a domain is of that machine's own agents, which only a link for both serves.
  defp served?(machine, domain) do
    domains = with %{allowed_domains: domains} <- Store.get(machine), do: domains
    domains = Enum.map(domains || [], &to_string/1)
    if domain, do: domain in domains, else: length(domains) > 1
  end

  defp new(project, name, domain) when is_binary(project) do
    %{
      "project" => project,
      "domain" => domain,
      "goes" => "Its thread is gone. A new one in #{name} gets this."
    }
  end

  defp new(_project, _name, _domain), do: nobody()

  defp nobody(words \\ "Its thread is gone, and no project can take a new one."),
    do: %{"project" => nil, "goes" => words}
end
