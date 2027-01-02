defmodule Ontic.Tools do
  @moduledoc """
  The tools agents call over `/mcp`, one registry for every harness.

  A tool is named `<family>.<tool>` and lives in a family module that
  implements this behaviour. `list/1` returns exactly what an agent version
  grants, so the list is a function of the definition alone: the same
  names, descriptions and input schemas on Claude, Codex, Antigravity and
  Grok. A grant names a tool (`ontology.search`) or a whole family
  (`ontology.*`), and `look.tokens`,
  `remember` and `recall` are listed for every agent, like the tools that start
  and follow another agent (`starts/0`). A session that may write
  nothing has no `remember`.

  Agents see each tool by its wire name (`wire_name/1`): the dotted name
  with its dot made an underscore, `ontology_search`. Antigravity refuses
  any MCP tool name outside `^[a-zA-Z0-9_-]{1,64}$`, and Claude already
  showed its agents the underscored form. The dotted name stays the one
  name inside Ontic: grants, the gate, holds, the thread and the specs.
  `wire_text/1` writes any text an agent reads in wire names.

  `call/3` runs a tool, called by its wire or its dotted name, only when
  the session's version grants it. Any other
  name answers `{:error, {:unknown_tool, name}}` and runs nothing. A tool
  that ran answers `{:ok, result}` or `{:error, message}`, and before
  either goes back:

    * every ref in an `{:ok, result}` of a fact the session sees is
      recorded against the session and its current turn, once per session,
      turn and ref (`served_refs`). A refusal serves nothing, and neither
      does a retired fact or one outside the session's domain;
    * a result whose writes were screened says which fields were stored
      redacted or unscreened, never repeating the text. It reads only the
      changes this call wrote (`Ontic.Ledger.collect/1`), so parallel
      calls in one turn never mix their notices.

  Families: memory, ontology, status, projects and agents, look, bw, conversations,
  outbox, archive, candidates, sources, workers, watches, pr, helpers, flows,
  swarm, events, messages, logs, thread, media, terminal and machine.
  """
  alias Ontic.Agents.Version
  alias Ontic.Evals.StandIns
  alias Ontic.Ledger
  alias Ontic.Ontology.Ref
  alias Ontic.Repo
  alias Ontic.Tools.{Aliases, Context, ServedRef, Visible}

  @type spec :: %{
          name: String.t(),
          description: String.t(),
          input_schema: map(),
          family: module()
        }

  @doc "The tools a family serves: name, agent-facing description and input schema."
  @callback tools() :: [%{name: String.t(), description: String.t(), input_schema: map()}]

  @doc "Runs one of the family's tools for the calling context."
  @callback call(name :: String.t(), args :: map(), Context.t()) ::
              {:ok, map()} | {:error, String.t() | map()}

  @families [
    Ontic.Tools.Memory,
    Ontic.Tools.Ontology,
    Ontic.Tools.Status,
    Ontic.Tools.Projects,
    Ontic.Tools.Agents,
    Ontic.Tools.Look,
    Ontic.Tools.Bw,
    Ontic.Tools.Conversations,
    Ontic.Tools.Outbox,
    Ontic.Tools.Archive,
    Ontic.Backfill.CandidateTools,
    Ontic.Tools.Sources,
    Ontic.Tools.Workers,
    Ontic.Tools.Patch,
    Ontic.Tools.Watches,
    Ontic.Tools.Pr,
    Ontic.Tools.Helpers,
    Ontic.Tools.Messages,
    Ontic.Tools.Logs,
    Ontic.Tools.Thread,
    Ontic.Tools.Media,
    Ontic.Tools.Shared,
    Ontic.Tools.Decisions,
    Ontic.Tools.Commitments,
    Ontic.Tools.Routines,
    Ontic.Tools.Flows,
    Ontic.Tools.Swarm,
    Ontic.Tools.Events,
    Ontic.Tools.Machine
  ]

  @always ["look.tokens", "remember", "recall"]

  # Every agent may start any other and follow what it started, unless its
  # version has them in `tools_off`.
  @starts ~w(helpers.ask helpers.council helpers.settle
             workers.start workers.status workers.read workers.message workers.stop
             flows.start flows.status flows.cancel
             thread.open messages.send messages.reply)

  # The sessions that are agents of their own. An extractor, an eval and a side
  # chat only read.
  @agents [:chat, :worker, :helper]

  # Sessions that may write nothing, or only candidates.
  @no_remember [:eval, :side_chat, :extractor]

  # A tool granted with another: media.generate_image shows its image the
  # way thread.show_image does, so whatever may show images may make them. A
  # swarm is workers who write to each other, so it has no switch of its own. Events wake their
  # reader later, as a watch does. A terminal stands beside the thread, as a shown file does. Who
  # sets the switches of a machine is asked of the session (`Ontic.Tools.Machine.may?/1`).
  @companions %{
    "machine.switches" => "status.instances",
    "media.generate_image" => "thread.show_image",
    "workers.read" => "workers.status",
    "swarm.start" => "workers.start",
    "swarm.finish" => "workers.start",
    "swarm.stop" => "workers.start",
    "swarm.post" => "messages.send",
    "swarm.read" => "messages.send",
    "events.subscribe" => "watches.create",
    "events.list" => "watches.list",
    "events.recent" => "watches.list",
    "events.update" => "watches.create",
    "events.unsubscribe" => "watches.cancel",
    "terminal.list" => "thread.show_file",
    "terminal.open" => "thread.show_file",
    "terminal.run" => "thread.show_file",
    "terminal.read" => "thread.show_file",
    "terminal.send" => "thread.show_file",
    "terminal.close" => "thread.show_file"
  }

  @doc "The tools that start another agent and follow it. Every agent has them until they are switched off."
  @spec starts() :: [String.t()]
  def starts, do: @starts

  @doc "The `starts/0` tools that `grants` name themselves."
  @spec starts([String.t()]) :: [String.t()]
  def starts(grants), do: Enum.filter(@starts, &grants?(grants || [], &1))

  @doc "The `starts/0` tools that the switch of `grant` on an agent's page turns on and off."
  @spec starts_of(String.t()) :: [String.t()]
  def starts_of("thread.*"), do: []
  def starts_of(grant), do: starts([grant])

  @doc """
  What a session of `kind` on `version` holds: its grants, and for an agent the
  tools that start others, less those switched off (`Ontic.Agents.tools_off/1`). A worker has the
  terminals beside it, whatever its template names: it has a shell, and the owner can ask for one.
  """
  @spec held(map(), atom()) :: [String.t()]
  def held(version, kind \\ :chat) do
    grants = Map.get(version, :tools) || []
    grants = if kind == :worker, do: grants ++ ["terminal.*"], else: grants

    if kind in @agents,
      do: Enum.uniq(grants ++ (@starts -- Ontic.Agents.tools_off(version))),
      else: grants
  end

  @doc """
  The family modules, `Ontic.Tools.Terminal` only while terminals are on. `config :ontic, Ontic.Tools, extra_families: [...]`
  adds test-only families, such as the visibility sweep's probe.
  """
  @spec families() :: [module()]
  def families,
    do:
      @families ++
        if(Ontic.Terminals.on?(), do: [Ontic.Tools.Terminal], else: []) ++
        Keyword.get(Ontic.Env.get(__MODULE__, []), :extra_families, [])

  @doc "Every tool Ontic serves, in family order."
  @spec all() :: [spec()]
  def all do
    for family <- families(), spec <- specs(family), do: Map.put(spec, :family, family)
  end

  # Each family named once, so a reader (and the spec gate) can follow the
  # registry to the code it runs.
  defp specs(Ontic.Tools.Memory), do: Ontic.Tools.Memory.tools()
  defp specs(Ontic.Tools.Ontology), do: Ontic.Tools.Ontology.tools()
  defp specs(Ontic.Tools.Status), do: Ontic.Tools.Status.tools()
  defp specs(Ontic.Tools.Projects), do: Ontic.Tools.Projects.tools()
  defp specs(Ontic.Tools.Agents), do: Ontic.Tools.Agents.tools()
  defp specs(Ontic.Tools.Look), do: Ontic.Tools.Look.tools()
  defp specs(Ontic.Tools.Bw), do: Ontic.Tools.Bw.tools()
  defp specs(Ontic.Tools.Conversations), do: Ontic.Tools.Conversations.tools()
  defp specs(Ontic.Tools.Outbox), do: Ontic.Tools.Outbox.tools()
  defp specs(Ontic.Tools.Archive), do: Ontic.Tools.Archive.tools()
  defp specs(Ontic.Backfill.CandidateTools), do: Ontic.Backfill.CandidateTools.tools()
  defp specs(Ontic.Tools.Sources), do: Ontic.Tools.Sources.tools()
  defp specs(Ontic.Tools.Patch), do: Ontic.Tools.Patch.tools()
  defp specs(Ontic.Tools.Workers), do: Ontic.Tools.Workers.tools()
  defp specs(Ontic.Tools.Watches), do: Ontic.Tools.Watches.tools()
  defp specs(Ontic.Tools.Pr), do: Ontic.Tools.Pr.tools()
  defp specs(Ontic.Tools.Helpers), do: Ontic.Tools.Helpers.tools()
  defp specs(Ontic.Tools.Messages), do: Ontic.Tools.Messages.tools()
  defp specs(Ontic.Tools.Logs), do: Ontic.Tools.Logs.tools()
  defp specs(Ontic.Tools.Thread), do: Ontic.Tools.Thread.tools()
  defp specs(Ontic.Tools.Media), do: Ontic.Tools.Media.tools()
  defp specs(Ontic.Tools.Shared), do: Ontic.Tools.Shared.tools()
  defp specs(Ontic.Tools.Decisions), do: Ontic.Tools.Decisions.tools()
  defp specs(Ontic.Tools.Commitments), do: Ontic.Tools.Commitments.tools()
  defp specs(Ontic.Tools.Routines), do: Ontic.Tools.Routines.tools()
  defp specs(Ontic.Tools.Flows), do: Ontic.Tools.Flows.tools()
  defp specs(Ontic.Tools.Swarm), do: Ontic.Tools.Swarm.tools()
  defp specs(Ontic.Tools.Events), do: Ontic.Tools.Events.tools()
  defp specs(Ontic.Tools.Machine), do: Ontic.Tools.Machine.tools()
  defp specs(Ontic.Tools.Terminal), do: Ontic.Tools.Terminal.tools()
  defp specs(extra), do: extra.tools()

  defp run(Ontic.Tools.Memory, name, args, ctx), do: Ontic.Tools.Memory.call(name, args, ctx)
  defp run(Ontic.Tools.Ontology, name, args, ctx), do: Ontic.Tools.Ontology.call(name, args, ctx)
  defp run(Ontic.Tools.Status, name, args, ctx), do: Ontic.Tools.Status.call(name, args, ctx)
  defp run(Ontic.Tools.Projects, name, args, ctx), do: Ontic.Tools.Projects.call(name, args, ctx)
  defp run(Ontic.Tools.Agents, name, args, ctx), do: Ontic.Tools.Agents.call(name, args, ctx)
  defp run(Ontic.Tools.Look, name, args, ctx), do: Ontic.Tools.Look.call(name, args, ctx)
  defp run(Ontic.Tools.Bw, name, args, ctx), do: Ontic.Tools.Bw.call(name, args, ctx)

  defp run(Ontic.Tools.Conversations, name, args, ctx),
    do: Ontic.Tools.Conversations.call(name, args, ctx)

  defp run(Ontic.Tools.Outbox, name, args, ctx), do: Ontic.Tools.Outbox.call(name, args, ctx)
  defp run(Ontic.Tools.Patch, name, args, ctx), do: Ontic.Tools.Patch.call(name, args, ctx)
  defp run(Ontic.Tools.Workers, name, args, ctx), do: Ontic.Tools.Workers.call(name, args, ctx)
  defp run(Ontic.Tools.Watches, name, args, ctx), do: Ontic.Tools.Watches.call(name, args, ctx)
  defp run(Ontic.Tools.Pr, name, args, ctx), do: Ontic.Tools.Pr.call(name, args, ctx)
  defp run(Ontic.Tools.Helpers, name, args, ctx), do: Ontic.Tools.Helpers.call(name, args, ctx)
  defp run(Ontic.Tools.Messages, name, args, ctx), do: Ontic.Tools.Messages.call(name, args, ctx)

  defp run(Ontic.Tools.Archive, name, args, ctx), do: Ontic.Tools.Archive.call(name, args, ctx)

  defp run(Ontic.Backfill.CandidateTools, name, args, ctx),
    do: Ontic.Backfill.CandidateTools.call(name, args, ctx)

  defp run(Ontic.Tools.Sources, name, args, ctx), do: Ontic.Tools.Sources.call(name, args, ctx)
  defp run(Ontic.Tools.Logs, name, args, ctx), do: Ontic.Tools.Logs.call(name, args, ctx)
  defp run(Ontic.Tools.Thread, name, args, ctx), do: Ontic.Tools.Thread.call(name, args, ctx)
  defp run(Ontic.Tools.Media, name, args, ctx), do: Ontic.Tools.Media.call(name, args, ctx)

  defp run(Ontic.Tools.Shared, name, args, ctx), do: Ontic.Tools.Shared.call(name, args, ctx)

  defp run(Ontic.Tools.Decisions, name, args, ctx),
    do: Ontic.Tools.Decisions.call(name, args, ctx)

  defp run(Ontic.Tools.Commitments, name, args, ctx),
    do: Ontic.Tools.Commitments.call(name, args, ctx)

  defp run(Ontic.Tools.Routines, name, args, ctx), do: Ontic.Tools.Routines.call(name, args, ctx)
  defp run(Ontic.Tools.Flows, name, args, ctx), do: Ontic.Tools.Flows.call(name, args, ctx)
  defp run(Ontic.Tools.Swarm, name, args, ctx), do: Ontic.Tools.Swarm.call(name, args, ctx)

  defp run(Ontic.Tools.Events, name, args, ctx), do: Ontic.Tools.Events.call(name, args, ctx)

  defp run(Ontic.Tools.Machine, name, args, ctx), do: Ontic.Tools.Machine.call(name, args, ctx)
  defp run(Ontic.Tools.Terminal, name, args, ctx), do: Ontic.Tools.Terminal.call(name, args, ctx)

  defp run(extra, name, args, ctx), do: extra.call(name, args, ctx)

  @doc "The tools a version itself grants, in registry order."
  @spec granted(Version.t()) :: [spec()]
  def granted(%Version{tools: grants}), do: named(grants || [])

  defp named(grants), do: Enum.filter(all(), &grants?(grants, &1.name))

  @doc """
  Whether `grants` cover tool `name`: by its name, its family's wildcard
  (`helpers.*`), because every agent gets it, or because they cover the
  tool it rides with (`media.generate_image` with `thread.show_image`).
  The patch broker always requires the explicit `patch.apply` grant.
  """
  @spec grants?([String.t()], String.t()) :: boolean()
  def grants?(grants, "patch.apply"), do: "patch.apply" in grants

  def grants?(grants, name) do
    [family | _] = String.split(name, ".", parts: 2)
    companion = @companions[name]

    name in @always or name in grants or "#{family}.*" in grants or
      (companion != nil and grants?(grants, companion))
  end

  @doc """
  What `tools/list` answers, in wire names: for a version, every tool it
  grants; for a session's context, those it grants less any its thread
  cannot run now (`media.generate_image` with no image backend,
  ontic.tools.generate_image).
  """
  @spec list(Version.t() | Context.t()) :: [map()]
  def list(%Context{} = ctx) do
    ctx
    |> context_granted()
    |> Enum.filter(&available?(&1, ctx))
    |> Enum.map(&session_schema(&1, ctx))
    |> wire()
    |> Kernel.++(Ontic.Mcp.Mounts.list(ctx))
  end

  def list(%Version{} = version), do: list(version, :chat)

  @doc "What `list/1` answers for a session of `kind` on `version`, before its thread is known."
  @spec list(Version.t(), atom()) :: [map()]
  def list(%Version{} = version, kind), do: version |> granted_to(kind) |> wire()

  defp context_granted(%Context{} = ctx), do: granted_to(ctx.version, StandIns.plays(ctx.session))

  defp granted_to(version, kind) do
    version
    |> held(kind)
    |> named()
    |> Enum.reject(&(barred?(&1.name, kind) or no_shell?(&1, version, kind)))
  end

  defp no_shell?(%{family: Ontic.Tools.Terminal}, version, kind), do: not shell?(version, kind)

  defp no_shell?(_spec, _version, _kind), do: false

  # A terminal is a shell, so only who has one of its own gets it, and no one who just reads.
  defp shell?(version, kind),
    do: kind in [:chat, :worker] and Map.get(version, :builtin_tools) != false

  @doc "Whether a session of `kind` on `version` can open a terminal beside it."
  @spec terminals?(map(), atom()) :: boolean()
  def terminals?(version, kind),
    do:
      shell?(version, kind) and version |> held(kind) |> grants?("terminal.open") and
        Ontic.Terminals.on?()

  defp barred?("remember", kind), do: kind in @no_remember
  defp barred?("recall", kind), do: kind == :extractor
  defp barred?(_name, _kind), do: false

  defp pilot_lead?(ctx) do
    StandIns.plays(ctx.session) == :chat and
      Ontic.Threads.PMPilot.enabled?(ctx.session.project_id) and
      Ontic.Workers.Commitment.lead?(ctx.agent.id)
  end

  defp session_schema(spec, _ctx), do: spec

  defp available?(%{name: "workers.propose"}, ctx),
    do: pilot_lead?(ctx) and is_binary(Ontic.Workers.Proposal.origin(ctx))

  defp available?(%{family: Ontic.Tools.Media, name: name}, ctx),
    do: Ontic.Tools.Media.available?(name, ctx)

  defp available?(%{family: Ontic.Tools.Events}, _ctx), do: Ontic.Events.tools?()
  defp available?(%{family: Ontic.Tools.Machine}, ctx), do: Ontic.Tools.Machine.may?(ctx)
  defp available?(_spec, _ctx), do: true

  defp wire(specs) do
    names = names()

    for spec <- specs do
      %{
        "name" => wire_name(spec.name),
        "description" => wire_text(spec.description, names),
        "inputSchema" => spec.input_schema |> Aliases.declare() |> wire_schema(names)
      }
    end
  end

  # A schema's descriptions name other tools too (`bw.list` for a board).
  defp wire_schema(%{} = schema, names) do
    Map.new(schema, fn
      {key, text} when key in ["description", :description] and is_binary(text) ->
        {key, wire_text(text, names)}

      {key, value} ->
        {key, wire_schema(value, names)}
    end)
  end

  defp wire_schema(list, names) when is_list(list), do: Enum.map(list, &wire_schema(&1, names))
  defp wire_schema(other, _names), do: other

  @doc """
  The name a harness sees for tool `name`: `ontology.search` is
  `ontology_search`.
  """
  @spec wire_name(String.t()) :: String.t()
  def wire_name(name), do: String.replace(name, ".", "_")

  @doc """
  `text` with every tool Ontic serves named by its wire name, for
  anything an agent reads: descriptions, instructions, errors. Other
  dotted words (`Ontic.Tools`, `ontology.*`, `notes.md`) stay as they are.
  """
  @spec wire_text(String.t() | map()) :: String.t()
  def wire_text(text) when is_binary(text), do: wire_text(text, names())

  def wire_text(%{code: _, path: _, message: _} = error), do: Jason.encode!(error)

  @dotted ~r/(?<![\w.])[a-z]+\.[a-z][a-z_]*(?![\w])/

  defp wire_text(text, names) do
    Regex.replace(@dotted, text, fn name ->
      if MapSet.member?(names, name), do: wire_name(name), else: name
    end)
  end

  defp names, do: MapSet.new(all(), & &1.name)

  @doc """
  Runs tool `name` with `args` for `ctx`, when its version grants it.
  `name` is the wire name or the dotted name, since stored turns and any
  harness that kept the dot still send it.
  """
  @spec call(Context.t(), String.t(), map() | nil) ::
          {:ok, map()} | {:error, String.t() | map() | {:unknown_tool, String.t()}}
  def call(%Context{session: %{stand_ins: %{}}} = ctx, name, args) do
    # First of all, so nothing below runs in a trial, a tool that is added later included.
    StandIns.call(ctx, in_trial(ctx, name), name, if(is_map(args), do: args, else: %{}))
  end

  def call(%Context{} = ctx, name, args) do
    with {:ok, result} <- call_tool(ctx, name, args) do
      record_served!(ctx, own(result, args))
      {:ok, result}
    end
  end

  # A tool the agent sees: one of Ontic's own, or a read of a local MCP server.
  defp in_trial(ctx, name) do
    find(ctx, name) ||
      Enum.find_value(Ontic.Mcp.Mounts.list(ctx), fn tool ->
        if tool["name"] == name, do: %{name: name, input_schema: tool["inputSchema"]}
      end)
  end

  defp find(ctx, name),
    do: Enum.find(context_granted(ctx), &(&1.name == name or wire_name(&1.name) == name))

  defp call_tool(ctx, name, args) do
    case find(ctx, name) do
      nil ->
        Ontic.Mcp.Mounts.call(ctx, name, args || %{})

      spec ->
        args = if is_map(args), do: Aliases.accept(args, spec.input_schema), else: %{}
        if args["owner_agreed"] == true, do: Ontic.Domains.Crossing.agree(ctx.session)

        case Ledger.collect(fn -> run(spec.family, spec.name, args, ctx) end) do
          {{:ok, result}, changes} ->
            {:ok, with_screening(result, changes)}

          {{:error, %{code: _, path: _, message: _} = error}, _changes} ->
            {:error, error}

          {{:error, message}, _changes} when is_binary(message) ->
            {:error, message}
        end
    end
  end

  @doc "The fact refs a session was served in a turn, in the order first served."
  @spec served_refs(String.t(), pos_integer()) :: [String.t()]
  def served_refs(session_id, turn), do: Repo.all(ServedRef.for_turn(session_id, turn))

  @ref ~r/\bf-(?:[0-9a-z]){7}\b/

  # What an answer says of this machine's facts. Two machines can give different facts the
  # same ref, so a ref that another machine wrote names no fact here.
  # An answer from there names its machine also when the call did not.
  defp own(result, args) when is_map(result) and not is_struct(result) do
    named = [is_map(args) && args["instance"], result["instance"]]
    here = ["", Ontic.Instances.name()]

    if Enum.any?(named, &(is_binary(&1) and String.trim(&1) not in here)),
      do: %{},
      else: Map.delete(result, :linked_machines)
  end

  defp own(result, _args), do: result

  # Every ref-shaped string in an answer that is the ref of a fact the
  # session sees, recorded once per session, turn and ref.
  defp record_served!(ctx, result) do
    candidates =
      @ref
      |> Regex.scan(Jason.encode!(result))
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.filter(&Ref.valid?/1)

    visible = Visible.refs(ctx, candidates)
    rows = ServedRef.entries(ctx.session.id, ctx.turn, visible, DateTime.utc_now())

    if visible != [] do
      refs = MapSet.new(visible)

      pins =
        result
        |> Ontic.Context.TruthSet.returned(ctx)
        |> Enum.filter(&MapSet.member?(refs, &1.ref))

      {:ok, :ok} =
        Repo.transaction(fn ->
          Ontic.Turns.Evidence.record(ctx.session.id, ctx.turn, :tool, pins)
          ServedRef.insert!(rows)
        end)
    end
  end

  # The fields this call's own writes stored redacted or unscreened, by name.
  defp with_screening(result, changes) do
    redacted = changes |> Enum.flat_map(& &1.redacted_fields) |> field_names()
    unscreened = changes |> Enum.flat_map(& &1.unscreened_fields) |> field_names()

    notes =
      Enum.reject(
        [
          redacted != [] &&
            "Stored with [redacted] in place of what looked like a secret: #{Enum.join(redacted, ", ")}.",
          unscreened != [] &&
            "Stored as given but not screened, since secret-scan gave no verdict: #{Enum.join(unscreened, ", ")}."
        ],
        &(&1 == false)
      )

    if notes == [] do
      result
    else
      Map.put(result, :screening, %{redacted: redacted, unscreened: unscreened, notes: notes})
    end
  end

  # "agent_versions.instructions" reads as "instructions"; the reason the
  # ledger records reads as "the change's reason".
  defp field_names(fields) do
    fields
    |> Enum.map(fn
      "changes.reason" -> "the change's reason"
      field -> field |> String.split(".") |> List.last()
    end)
    |> Enum.uniq()
  end
end
