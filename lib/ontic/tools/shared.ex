defmodule Ontic.Tools.Shared do
  @moduledoc "Write and list the documents agents share within a project."
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema
  alias Ontic.Tools.Context
  alias Ontic.Tools.Status.Elsewhere

  alias Ontic.{Projects, Shared}
  alias Ontic.Projects.Project

  @project %{"project" => str("The project's slug. Defaults to this session's project.")}

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "shared.write",
        "Write a document for another agent on this machine. Pass its returned path and sha in your message. The folder is on this machine only: for an agent on another one, put the text in the message or push it on a branch.",
        Map.merge(@project, %{
          "name" => str("A path inside the shared folder, such as plans/rollout.md."),
          "text" => str("The full document.")
        }),
        ["name", "text"]
      ),
      tool(
        "shared.list",
        "List a project's shared documents and who wrote them. Name instance and project for those on another machine. Only their names come, so ask the project's PM there for a text.",
        Map.put(@project, "instance", Elsewhere.instance())
      )
    ]
  end

  @impl Ontic.Tools
  def call("shared.write", args, ctx) do
    with {:ok, project} <- project(args, ctx),
         {:ok, text} <- document(args["text"]) do
      Shared.write(project, args["name"], text, ctx)
    end
  end

  def call("shared.list", args, ctx) do
    Elsewhere.read("shared.list", args, ctx, "shared documents", fn ->
      with {:ok, project} <- project(args, ctx), do: Shared.list(project)
    end)
  end

  @doc "The documents of `project`, as `shared.list` has them."
  @spec listed(Project.t()) :: {:ok, map()} | {:error, String.t()}
  def listed(project), do: Shared.list(project)

  defp project(args, ctx) do
    case optional(args, "project") do
      nil ->
        session_project(ctx)

      slug ->
        case Projects.get_by_slug(slug, as: Context.read_scope(ctx)) do
          %Project{} = project -> {:ok, project}
          nil -> {:error, "No project named #{slug}."}
        end
    end
  end

  defp session_project(%{session: %{project_id: nil}}),
    do: {:error, "Name the project to share into."}

  defp session_project(ctx) do
    id = ctx.session.project_id

    case Projects.get(id, as: Context.read_scope(ctx)) do
      %Project{} = project ->
        {:ok, project}

      nil ->
        project = Projects.get(id, as: :owner)

        {:error,
         if(project,
           do: "No project named #{project.slug}.",
           else: "Name the project to share into."
         )}
    end
  end

  defp document(text) when is_binary(text), do: {:ok, text}
  defp document(_text), do: {:error, "Give the document text."}
end
