defmodule Ontic.Tools.Agents do
  @moduledoc """
  The agents family. Every save writes a new immutable version and applies
  at once, an agent's permission, profile, tools and mcpd mounts included,
  and a grant of `look.set_tokens` too (the owner's friction ruling,
  2026-12-04). The owner sees each agent's change as an `agent_changed` item
  that offers Restore to the version before it. A work login it
  may not pick is still refused at save (`Ontic.Domains.agent_refusal/3`).

  `expected_version` is optional for agents: without it a save applies over
  the version current when it lands.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Agents, Projects, Repo}
  alias Ontic.Agents.{Agent, Version}
  alias Ontic.Projects.Project
  alias Ontic.Safety.AskFirst
  alias Ontic.Tools.{Context, Render}
  alias Ontic.Tools.Status.Elsewhere

  @definition %{
    "instructions" => str("What the agent is told at the start of every session."),
    "tools" => strs("Ontic tools it may call: family.tool, or family.* for a whole family."),
    "skills" => strs("Skills it may load."),
    "mcpd_mounts" => strs("mcpd mounts it may call, such as slack or jira."),
    "builtin_tools" => bool("Whether the harness's own tools stay on."),
    "harness" => enum(~w(claude codex antigravity grok), "Which harness runs it."),
    "model" => str("The model, such as opus."),
    "profile" => str("The harness profile it runs under, such as personal or work."),
    "permission" => enum(~w(run_free ask), "run_free acts and reports; ask asks before acting.")
  }

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "agents.create",
        "Create an agent at v1. #{Ontic.Identity.display_name()} hears about it in a report.",
        Map.merge(@definition, %{
          "slug" => str("Lowercase letters, digits and dashes."),
          "name" => str("How #{Ontic.Identity.display_name()} reads it, such as Project PM."),
          "kind" => enum(~w(chat worker_template system), "chat, worker_template or system."),
          "project" =>
            str("The project it serves: slug or id. None for an agent of every project.")
        }),
        ["slug", "name", "kind", "harness", "model", "profile", "permission"]
      ),
      tool(
        "agents.get",
        "Read an agent's whole current definition: its instructions, tools, skills and mcpd mounts, with harness, model, profile and permission. Read it before agents.update, which replaces each list and text you send. switched_off names the tools every agent has that are off for this one. host is the machine saved as its Host, or null. An answer from another machine leaves it out and says so in left_out. Name instance to read one on another of #{Ontic.Identity.display_name()}'s machines, where only its own agents can change it.",
        %{
          "agent" => str("The agent's slug or id."),
          "instance" => Elsewhere.instance()
        },
        ["agent"]
      ),
      tool(
        "agents.update",
        "Change an agent's definition: a new version that applies at once, permission, profile, tools and mcpd mounts included. #{Ontic.Identity.display_name()} sees each change with Restore to the version before it. A work login you may not pick is refused.",
        Map.merge(@definition, %{
          "agent" => str("The agent's slug or id."),
          "expected_version" => int("The version you last read. Default: the current one."),
          "name" => str("A new name."),
          "project" => str("A new project: slug or id.")
        }),
        ["agent"]
      ),
      tool(
        "agents.restore_version",
        "Restore an agent to an earlier version: writes a new version equal to it, which applies at once.",
        %{
          "agent" => str("The agent's slug or id."),
          "version" => int("The version to restore."),
          "expected_version" => int("The version you last read. Default: the current one.")
        },
        ["agent", "version"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("agents.create", args, ctx) do
    if Map.has_key?(args, "autonomy") do
      {:error, Render.error(:owner_only)}
    else
      with :ok <- may_free(args, ctx),
           {:ok, attrs} <- attrs(args, ctx, [:slug, :name, :kind]) do
        case Agents.create(ctx.actor, attrs) do
          {:ok, %{agent: agent, version: version}} ->
            {:ok,
             %{
               agent: agent(agent),
               definition: definition(version),
               message:
                 "Created #{agent.name} at v1. #{Ontic.Identity.display_name()} hears about it in a report." <>
                   left_out(attrs, version)
             }}

          {:error, reason} ->
            {:error, Render.error(reason)}
        end
      end
    end
  end

  def call("agents.get", args, ctx) do
    with {:ok, key} <- required(args, "agent") do
      Elsewhere.read("agents.get", args, ctx, "agents", fn ->
        with {:ok, agent} <- agent(key, ctx),
             do: {:ok, whole(agent, Agents.current_version(agent))}
      end)
    end
  end

  def call("agents.update", args, ctx) do
    if Map.has_key?(args, "autonomy") do
      {:error, Render.error(:owner_only)}
    else
      with :ok <- may_free(args, ctx),
           {:ok, key} <- required(args, "agent"),
           {:ok, agent} <- agent(key, ctx),
           {:ok, attrs} <- attrs(args, ctx, [:name]) do
        expected = integer(args, "expected_version") || agent.version
        saved(Agents.update(ctx.actor, agent, attrs, expected), attrs)
      end
    end
  end

  def call("agents.restore_version", args, ctx) do
    with {:ok, key} <- required(args, "agent"),
         {:ok, agent} <- agent(key, ctx),
         k when is_integer(k) <- integer(args, "version") || {:error, "version is required."} do
      expected = integer(args, "expected_version") || agent.version
      saved(Agents.restore_version(ctx.actor, agent, k, expected))
    end
  end

  @doc "What `agents.get` answers of `agent` at `version`."
  @spec whole(Agent.t(), Version.t()) :: map()
  def whole(agent, version) do
    %{
      agent: agent(agent),
      definition: definition(version),
      switched_off: Agents.tools_off(version)
    }
  end

  # copy: agent
  defp may_free(%{"permission" => "run_free"}, ctx) do
    if AskFirst.keeps?(ctx.session),
      do:
        {:error,
         "You ask first, and an agent that asks cannot set Run free here, so nothing was saved. Leave permission as it is, or set it to ask. Only #{Ontic.Identity.display_name()} changes that, in Settings, Safety."},
      else: :ok
  end

  defp may_free(_args, _ctx), do: :ok

  # The local reads asked for that the agent's login does not have.
  defp left_out(attrs, version) do
    case for("local." <> _ = grant <- attrs[:tools] || [], grant not in version.tools, do: grant) do
      [] ->
        ""

      grants ->
        " Left out, since #{version.profile} does not have them: #{Enum.join(grants, ", ")}."
    end
  end

  defp saved(result, attrs \\ %{})

  defp saved({:ok, %{agent: agent, version: version, item: item}}, attrs) do
    {:ok,
     %{
       agent: agent(agent),
       definition: definition(version),
       version: version.n,
       item: item && item.id,
       message:
         "Saved as v#{version.n} and applied now. #{Ontic.Identity.display_name()} sees the change with Restore to v#{version.n - 1}." <>
           left_out(attrs, version)
     }}
  end

  defp saved({:error, reason}, _attrs), do: {:error, Render.error(reason)}

  defp agent(key, ctx) do
    with %Agent{} = agent <- Agents.get(key),
         true <- visible?(agent, ctx) do
      {:ok, agent}
    else
      _ -> {:error, "Unknown agent #{key}."}
    end
  end

  defp visible?(%Agent{project_id: nil}, _ctx), do: true

  defp visible?(%Agent{project_id: id}, ctx) do
    not Context.work?(ctx) or ctx.shared_project_id == id or
      match?(%Project{domain: :work}, Repo.get(Project, id))
  end

  defp attrs(args, ctx, extra) do
    attrs = take(args, extra ++ (Version.definition() -- [:autonomy]))

    case optional(args, "project") do
      nil ->
        {:ok, attrs}

      key ->
        project = Projects.get_by_id_or_slug(key, as: Context.read_scope(ctx))

        if project,
          do: {:ok, Map.put(attrs, :project_id, project.id)},
          else: {:error, "Unknown project #{key}."}
    end
  end

  defp agent(%Agent{} = a), do: %{slug: a.slug, name: a.name, kind: a.kind, version: a.version}

  defp definition(%Version{} = v) do
    %{
      version: v.n,
      harness: v.harness,
      model: v.model,
      profile: v.profile,
      permission: v.permission,
      host: v.default_instance,
      tools: v.tools,
      skills: v.skills,
      mcpd_mounts: v.mcpd_mounts,
      builtin_tools: v.builtin_tools,
      instructions: v.instructions
    }
  end
end
