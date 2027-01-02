defmodule Ontic.Harness.Codex.Schema do
  @moduledoc """
  The contract Ontic holds Codex's app-server protocol to
  (ontic.harness.codex.schema_contract): priv/codex_schema is the output of
  `codex app-server generate-json-schema --experimental` from codex-cli 0.174.0,
  since every session asks for the experimental API, and every
  line `Ontic.Harness.Codex` writes and every recorded server line under
  test/fixtures/codex validates against it.

  The bundle `codex_app_server_protocol.schemas.json` holds every
  definition, so one JSON pointer resolver covers all the `$ref`s. The
  validator covers the draft-07 keywords the generated schema uses: `$ref`,
  `type`, `enum`, `properties`, `required`, `additionalProperties`,
  `items`, `anyOf`, `oneOf`, `allOf`, `minimum` and `minLength`.
  `format` and the annotations are ignored.

  What Ontic writes is held strictly: inside a request's `params` and a
  response's `result`, a key the schema does not declare is an error, so a
  stale key such as Brain v1's `conversationId` fails by name. Server lines
  are held loosely, as Codex may add fields. The JSON-RPC envelope is never
  strict: Codex omits `jsonrpc`, and its notifications carry `emittedAtMs`.

  Errors read `"<method>: <path> <problem>"`, the path from the message
  root, such as `"turn/start: params.conversationId is not in the schema"`.
  The pinned bundle is read once and kept in `:persistent_term`.

  `check_contract/1` holds a fresh bundle, from whatever codex is installed,
  to the part of the protocol Ontic uses (ontic.harness.codex.protocol_canary),
  so `Ontic.Harness.Codex.Canary` passes additive releases and catches
  breaking ones:

    * every message in `contract_client_messages/0`, built by
      `Ontic.Harness.Codex`'s own builders, validates strictly, and every
      key it sends is declared somewhere under `$ref`, `allOf`, `anyOf` or
      `oneOf`;
    * every field `Ontic.Harness.Codex` reads from a response, notification
      or server request still exists, `ThreadItem` fields per item type,
      and every enum value it matches on is still allowed.

  Server `required` lists are never checked: a field Codex starts to send
  is additive. A fresh bundle is passed down every resolver and never
  stored, so live sessions keep validating against the pin.
  """

  alias Ontic.Harness.Codex

  @bundle "codex_app_server_protocol.schemas.json"

  @type direction :: :client | :server
  @type error :: String.t()

  @doc "The directory of the pinned schema."
  @spec dir() :: Path.t()
  def dir, do: Application.app_dir(:ontic, "priv/codex_schema")

  @doc """
  Validates one message in `direction`: `:client` for a line Ontic writes,
  `:server` for a line Codex prints. `requests` maps the ids of requests
  the other side sent to their methods, so a response validates against its
  method's response schema. `bundle` defaults to the pinned one. Returns
  `:ok` or `{:error, errors}`.
  """
  @spec validate(map(), direction(), %{optional(term()) => String.t()}) ::
          :ok | {:error, [error()]}
  def validate(message, direction, requests \\ %{}),
    do: validate(message, direction, requests, bundle())

  @spec validate(map(), direction(), %{optional(term()) => String.t()}, map()) ::
          :ok | {:error, [error()]}
  def validate(%{"method" => method} = msg, direction, _requests, bundle)
      when is_binary(method) do
    {envelope, label} =
      case {direction, Map.has_key?(msg, "id")} do
        {:client, true} -> {"ClientRequest", method}
        {:client, false} -> {"ClientNotification", method}
        {:server, true} -> {"ServerRequest", method}
        {:server, false} -> {"ServerNotification", method}
      end

    strict? = direction == :client

    case branch(envelope, method, bundle) do
      nil ->
        {:error, ["#{label}: #{envelope} has no method #{method}"]}

      schema ->
        msg
        |> check(schema, [], %{strict?: false, strict_at: if(strict?, do: "params")}, bundle)
        |> result(label)
    end
  end

  def validate(%{"id" => id, "result" => result}, direction, requests, bundle) do
    method = Map.get(requests, id)
    label = if method, do: "#{method} response", else: "response #{inspect(id)}"

    case method && response_schema(method, direction, bundle) do
      nil when method == nil ->
        {:error, ["#{label}: no request with this id"]}

      nil ->
        {:error, ["#{label}: the schema has no response for #{method}"]}

      schema ->
        result
        |> check(schema, ["result"], %{strict?: direction == :client, strict_at: nil}, bundle)
        |> result(label)
    end
  end

  def validate(%{"id" => _id, "error" => error}, _direction, _requests, bundle) do
    error
    |> check(%{"$ref" => "#/definitions/JSONRPCErrorError"}, ["error"], loose(), bundle)
    |> result("error response")
  end

  def validate(_msg, _direction, _requests, _bundle),
    do: {:error, ["message: neither a request, a notification nor a response"]}

  @doc "Validates `message` as a line Ontic writes; raises naming the method and field."
  @spec validate!(map(), %{optional(term()) => String.t()}) :: :ok
  def validate!(message, requests \\ %{}) do
    case validate(message, :client, requests) do
      :ok -> :ok
      {:error, errors} -> raise ArgumentError, Enum.join(errors, "; ")
    end
  end

  @doc """
  Validates a recording in the fixture format (one `{"dir": "in" | "out",
  "msg": ...}` per line; other records are skipped). Returns the errors, each
  prefixed with `"<name>:<line> "`.
  """
  @spec validate_recording([map()], String.t()) :: [error()]
  def validate_recording(records, name) do
    {errors, _ids} =
      records
      |> Enum.with_index(1)
      |> Enum.reduce({[], %{in: %{}, out: %{}}}, fn {record, n}, {errors, ids} ->
        case record do
          %{"dir" => dir, "msg" => msg} when dir in ["in", "out"] ->
            {direction, mine, theirs} =
              if dir == "out", do: {:client, :out, :in}, else: {:server, :in, :out}

            ids = track(ids, mine, msg)

            case validate(msg, direction, ids[theirs]) do
              :ok -> {errors, ids}
              {:error, found} -> {errors ++ Enum.map(found, &"#{name}:#{n} #{&1}"), ids}
            end

          _other ->
            {errors, ids}
        end
      end)

    errors
  end

  @doc """
  The contract over a fixture directory: every top-level `*.jsonl`
  recording in `dir` validates, its "out" lines as Ontic's and its "in"
  lines as Codex's. Subdirectories (rollouts, the stale v1 sample) are not
  app-server lines. Returns the errors, empty when all validate.
  """
  @spec validate_recordings(Path.t()) :: [error()]
  def validate_recordings(dir) do
    dir
    |> Path.join("*.jsonl")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.flat_map(fn path ->
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
      |> validate_recording(Path.basename(path))
    end)
  end

  defp track(ids, side, %{"method" => method, "id" => id}),
    do: Map.update!(ids, side, &Map.put(&1, id, method))

  defp track(ids, _side, _msg), do: ids

  defp result([], _label), do: :ok
  defp result(errors, label), do: {:error, Enum.map(errors, &"#{label}: #{&1}")}

  defp loose, do: %{strict?: false, strict_at: nil}

  ## The contract a fresh schema is held to

  # The ids of the server requests the contract's answers reply to.
  @answered %{
    41 => "item/commandExecution/requestApproval",
    42 => "item/fileChange/requestApproval",
    43 => "mcpServer/elicitation/request",
    44 => "item/tool/requestUserInput"
  }

  @doc """
  Every kind of message Ontic writes to Codex, each built by
  `Ontic.Harness.Codex`'s own builder: `initialize`, `initialized`,
  `thread/start` and `thread/resume`, `thread/metadata/update`, `mcpServerStatus/list`,
  `skills/list`, a `turn/start` with text, a skill and a local image,
  `turn/steer`, `turn/interrupt`, accept, decline and cancel answers to command, file
  and MCP elicitation requests, an answer to a requestUserInput question,
  and the error for an unsupported request.
  """
  @spec contract_client_messages() :: [map()]
  def contract_client_messages do
    cwd = "/tmp/ontic-contract"

    skill =
      Ontic.Commands.normalize(%{
        "name" => "contract-check",
        "path" => Path.join(cwd, "skills/contract-check/SKILL.md")
      })

    state = %{
      cwd: cwd,
      model: "gpt-5",
      access_program: "daybreakBlue",
      instructions: "Answer briefly.",
      resume_id: nil,
      thread: "thr_contract",
      skills: [skill],
      turn: %{id: "turn_contract", cancel: nil}
    }

    prompt = %{
      message_id: "m-contract",
      text: "$contract-check go",
      context: nil,
      attachments: [%{mime: "image/png", path: Path.join(cwd, "shot.png")}]
    }

    requests = [
      {"initialize", Codex.initialize_params()},
      {"thread/start", Codex.thread_params(state)},
      {"thread/resume", Codex.thread_params(%{state | resume_id: "thr_contract"})},
      {"thread/metadata/update", Codex.daybreak_params(state)},
      {"mcpServerStatus/list", Codex.mcp_status_params(state)},
      {"skills/list", Codex.skills_params(state)},
      {"turn/start", Codex.turn_params(prompt, state)},
      {"turn/steer", Codex.steer_params(prompt, state)},
      {"turn/interrupt", Codex.interrupt_params(state)}
    ]

    answers =
      for verdict <- ~w(accept decline cancel),
          {id, kind} <- [{41, :command}, {42, :file}, {43, :elicitation}],
          do: decode(Codex.answer_line(%{request_id: id, kind: kind}, verdict))

    written =
      requests
      |> Enum.with_index(1)
      |> Enum.map(fn {{method, params}, id} ->
        %{"id" => id, "method" => method, "params" => params}
      end)

    [hd(written), %{"method" => "initialized"} | tl(written)] ++
      answers ++
      [
        decode(Codex.question_line(%{request_id: 44}, %{"color" => ["Blue"]})),
        decode(Codex.unsupported_line(45, "item/tool/call"))
      ]
  end

  defp decode(iodata), do: iodata |> IO.iodata_to_binary() |> Jason.decode!()

  @doc """
  Holds the bundle in `dir` to Ontic's contract (`check_contract/1`).
  A missing or unreadable bundle is one error, never a raise.
  """
  @spec check_contract_dir(Path.t()) :: [error()]
  def check_contract_dir(dir) do
    with {:ok, text} <- File.read(Path.join(dir, @bundle)),
         {:ok, %{"definitions" => %{}} = bundle} <- Jason.decode(text) do
      check_contract(bundle)
    else
      _ -> ["#{@bundle} is missing or invalid JSON"]
    end
  rescue
    e -> ["#{@bundle} could not be read: #{Exception.message(e)}"]
  end

  @doc """
  The ways `bundle` breaks Ontic's use of the protocol, empty when it keeps
  every method, sent key, read field and matched enum value. Additions
  never count.
  """
  @spec check_contract(map()) :: [error()]
  def check_contract(bundle) do
    sent =
      Enum.flat_map(contract_client_messages(), fn msg ->
        case validate(msg, :client, @answered, bundle) do
          :ok -> sent_keys(msg, bundle)
          {:error, errors} -> errors ++ sent_keys(msg, bundle)
        end
      end)

    read = Enum.flat_map(reads(), &read_errors(&1, bundle))
    Enum.uniq(sent ++ read)
  end

  # Every key Ontic sends inside params or result is declared by some node
  # the value can match, across $ref, allOf, anyOf and oneOf, which the
  # validator's strictness leaves to the branches.
  defp sent_keys(%{"method" => method, "params" => params} = msg, bundle) do
    envelope = if Map.has_key?(msg, "id"), do: "ClientRequest", else: "ClientNotification"

    case branch(envelope, method, bundle) do
      nil ->
        []

      branch ->
        labelled(undeclared(params, branch["properties"]["params"], ["params"], bundle), method)
    end
  end

  defp sent_keys(%{"id" => id, "result" => result}, bundle) do
    method = Map.fetch!(@answered, id)

    case response_schema(method, :client, bundle) do
      nil -> []
      schema -> labelled(undeclared(result, schema, ["result"], bundle), "#{method} response")
    end
  end

  defp sent_keys(_msg, _bundle), do: []

  defp labelled(errors, label), do: Enum.map(errors, &"#{label}: #{&1}")

  defp undeclared(value, schema, path, bundle) when is_map(value) do
    nodes = nodes([schema], value, bundle)
    open? = Enum.any?(nodes, &open?/1)

    Enum.flat_map(value, fn {key, sub} ->
      declared = for %{"properties" => %{^key => s}} <- nodes, do: s
      additional = for %{"additionalProperties" => %{} = s} <- nodes, do: s

      cond do
        declared != [] -> undeclared(sub, %{"anyOf" => declared}, path ++ [key], bundle)
        additional != [] -> undeclared(sub, %{"anyOf" => additional}, path ++ [key], bundle)
        open? -> []
        true -> [at(path ++ [key], "is not in the schema")]
      end
    end)
  end

  defp undeclared(value, schema, path, bundle) when is_list(value) do
    case for %{"items" => %{} = items} <- nodes([schema], value, bundle), do: items do
      [] ->
        []

      items ->
        value
        |> Enum.with_index()
        |> Enum.flat_map(fn {v, i} ->
          undeclared(v, %{"anyOf" => items}, path ++ [i], bundle)
        end)
    end
  end

  defp undeclared(_value, _schema, _path, _bundle), do: []

  # A node that takes any key: an explicit additionalProperties, or an
  # object with no properties and nothing combined.
  defp open?(node) do
    case node["additionalProperties"] do
      false -> false
      nil -> not Enum.any?(~w(properties allOf anyOf oneOf $ref enum), &Map.has_key?(node, &1))
      _schema -> true
    end
  end

  # The schema nodes `schemas` stand for, with $ref, allOf, anyOf and oneOf
  # flattened. A value that carries a method or type tag narrows anyOf and
  # oneOf to the alternatives it names, and only nodes whose type admits the
  # value are kept. `:any` narrows nothing.
  defp nodes(schemas, value, bundle) do
    schemas
    |> Enum.flat_map(&flatten(&1, value, bundle, %{}))
    |> Enum.filter(fn node -> value == :any or admits?(value, node["type"]) end)
  end

  defp flatten(true, _value, _bundle, _seen), do: [%{}]

  defp flatten(schema, value, bundle, seen) when is_map(schema) do
    combined? = Enum.any?(~w($ref allOf anyOf oneOf), &Map.has_key?(schema, &1))

    own =
      if combined? and not Map.has_key?(schema, "properties") and
           not Map.has_key?(schema, "additionalProperties"),
         do: [],
         else: [schema]

    referenced =
      case schema["$ref"] do
        ref when is_binary(ref) ->
          case pointer(ref, bundle) do
            nil -> []
            _target when is_map_key(seen, ref) -> []
            target -> flatten(target, value, bundle, Map.put(seen, ref, true))
          end

        _none ->
          []
      end

    alternatives =
      for key <- ~w(anyOf oneOf), options <- [schema[key]], is_list(options) do
        tagged = if is_map(value), do: Enum.filter(options, &tag?(value, &1, bundle)), else: []
        if tagged == [], do: options, else: tagged
      end

    combined = List.wrap(schema["allOf"]) ++ List.flatten(alternatives)
    own ++ referenced ++ Enum.flat_map(combined, &flatten(&1, value, bundle, seen))
  end

  defp flatten(_schema, _value, _bundle, _seen), do: []

  defp admits?(_value, nil), do: true
  defp admits?(value, types), do: Enum.any?(List.wrap(types), &type?(value, &1))

  ## What Ontic reads

  @thread_items [
    {"agentMessage", [~w(id), ~w(text), {~w(phase), ~w(final_answer)}]},
    {"reasoning", [~w(id)]},
    {"commandExecution",
     [
       ~w(id),
       ~w(command),
       ["commandActions", :items, "command"],
       ~w(cwd),
       ~w(aggregatedOutput),
       ~w(exitCode),
       {~w(status), ~w(declined failed)}
     ]},
    {"fileChange",
     [
       ~w(id),
       ["changes", :items, "path"],
       {["changes", :items, "kind", "type"], ~w(add delete)},
       {~w(status), ~w(declined failed)}
     ]},
    {"mcpToolCall",
     [
       ~w(id),
       ~w(server),
       ~w(tool),
       ~w(arguments),
       ~w(result content),
       ~w(error message),
       {~w(status), ~w(failed)}
     ]},
    {"dynamicToolCall", [~w(id), ~w(tool), ~w(arguments)]},
    {"webSearch", [~w(id), ~w(query)]},
    {"imageView", [~w(id), ~w(path)]},
    {"subAgentActivity",
     [~w(id), ~w(agentThreadId), ~w(agentPath), {~w(kind), ~w(started interacted)}]},
    {"collabAgentToolCall", [~w(id), ~w(tool)]}
  ]

  @error_kinds ~w(usageLimitExceeded unauthorized)

  # Each {kind, method, paths}: a path is a list of keys, `:items` for an
  # array's items and `{:type, tag}` for one variant of a tagged union, or
  # {path, values} for an enum whose values Ontic matches on.
  defp reads do
    items =
      for {type, paths} <- @thread_items, path <- paths do
        case path do
          {keys, values} -> {["item", {:type, type} | keys], values}
          keys -> ["item", {:type, type} | keys]
        end
      end

    tokens =
      for part <- ~w(total last),
          key <- ~w(inputTokens cachedInputTokens outputTokens),
          do: ["tokenUsage", part, key]

    [
      {:response, "initialize", [~w(userAgent)]},
      {:response, "thread/start", [~w(thread id), ~w(thread path), ~w(model)]},
      {:response, "thread/resume", [~w(thread id), ~w(thread path), ~w(model)]},
      {:response, "turn/steer", [~w(turnId)]},
      {:response, "turn/start", [~w(turn id)]},
      {:response, "mcpServerStatus/list",
       [
         ["data", :items, "name"],
         ["data", :items, "tools"],
         ["data", :items, "toolsError"],
         ["data", :items, "serverInfo"],
         {["data", :items, "runtimeStatus"],
          ~w(connected starting authenticationRequired failed cancelled disabled)}
       ]},
      {:response, "skills/list",
       for(key <- ~w(name path enabled description), do: ["data", :items, "skills", :items, key])},
      {:notification, "item/agentMessage/delta", [~w(threadId), ~w(itemId), ~w(delta)]},
      {:notification, "item/started", [~w(threadId) | items]},
      {:notification, "item/completed", [~w(threadId) | items]},
      {:notification, "thread/tokenUsage/updated",
       [
         ~w(threadId),
         ~w(tokenUsage total totalTokens),
         ~w(tokenUsage last totalTokens),
         ~w(tokenUsage modelContextWindow) | tokens
       ]},
      {:notification, "turn/started", [~w(threadId), ~w(turn id)]},
      {:notification, "turn/completed",
       [
         ~w(threadId),
         ~w(turn id),
         ~w(turn durationMs),
         {~w(turn status), ~w(completed interrupted failed)},
         ~w(turn error message),
         ~w(turn error additionalDetails),
         {~w(turn error codexErrorInfo), @error_kinds}
       ]},
      {:notification, "error",
       [
         ~w(threadId),
         ~w(willRetry),
         ~w(error message),
         ~w(error additionalDetails),
         {~w(error codexErrorInfo), @error_kinds}
       ]},
      {:notification, "mcpServer/startupStatus/updated",
       [
         ~w(name),
         ~w(error),
         {~w(status), ~w(starting ready)},
         {~w(failureReason), ~w(reauthenticationRequired)}
       ]},
      {:notification, "skills/changed", []},
      {:notification, "serverRequest/resolved", [~w(requestId)]},
      {:request, "item/commandExecution/requestApproval",
       [~w(threadId), ~w(itemId), ~w(command), ~w(cwd)]},
      {:request, "item/fileChange/requestApproval", [~w(threadId), ~w(itemId)]},
      {:request, "mcpServer/elicitation/request", [~w(threadId), ~w(serverName)]}
    ]
  end

  defp read_errors({:response, method, paths}, bundle) do
    label = "#{method} response"

    case response_schema(method, :server, bundle) do
      nil -> ["#{label}: the schema has no response for #{method}"]
      schema -> labelled(Enum.flat_map(paths, &read(schema, "result", &1, bundle)), label)
    end
  end

  defp read_errors({kind, method, paths}, bundle) do
    envelope = if kind == :request, do: "ServerRequest", else: "ServerNotification"

    case branch(envelope, method, bundle) do
      nil ->
        ["#{method}: #{envelope} has no method #{method}"]

      branch ->
        schema = branch["properties"]["params"]
        labelled(Enum.flat_map(paths, &read(schema, "params", &1, bundle)), method)
    end
  end

  defp read(schema, root, {path, values}, bundle) do
    case walk([schema], path, [root], bundle) do
      {:ok, schemas} ->
        allowed =
          for %{"enum" => enum} <- nodes(schemas, :any, bundle), value <- enum, do: value

        for value <- values,
            value not in allowed,
            do: shown([root | path]) <> " no longer allows #{inspect(value)}"

      {:error, error} ->
        [error]
    end
  end

  defp read(schema, root, path, bundle) do
    case walk([schema], path, [root], bundle) do
      {:ok, _schemas} -> []
      {:error, error} -> [error]
    end
  end

  defp walk(schemas, [], _seen, _bundle), do: {:ok, schemas}

  defp walk(schemas, [{:type, tag} = step | rest], seen, bundle) do
    variants =
      schemas
      |> nodes(%{"type" => tag}, bundle)
      |> Enum.filter(&(tag in (get_in(&1, ["properties", "type", "enum"]) || [])))

    case variants do
      [] -> {:error, shown(seen) <> " has no type #{tag}"}
      _ -> walk(variants, rest, seen ++ [step], bundle)
    end
  end

  defp walk(schemas, [:items | rest], seen, bundle) do
    case for %{"items" => %{} = items} <- nodes(schemas, :any, bundle), do: items do
      [] -> {:error, shown(seen) <> " is no longer an array"}
      items -> walk(items, rest, seen ++ [:items], bundle)
    end
  end

  defp walk(schemas, [key | rest], seen, bundle) do
    case for %{"properties" => %{^key => sub}} <- nodes(schemas, :any, bundle), do: sub do
      [] -> {:error, shown(seen ++ [key]) <> " is gone from the schema"}
      subs -> walk(subs, rest, seen ++ [key], bundle)
    end
  end

  defp shown(path) do
    Enum.reduce(path, "", fn
      :items, acc -> acc <> "[]"
      {:type, tag}, acc -> acc <> "(#{tag})"
      key, "" -> key
      key, acc -> acc <> "." <> key
    end)
  end

  ## Schemas

  defp bundle do
    case :persistent_term.get({__MODULE__, :bundle}, nil) do
      nil ->
        bundle = dir() |> Path.join(@bundle) |> File.read!() |> Jason.decode!()
        :persistent_term.put({__MODULE__, :bundle}, bundle)
        bundle

      bundle ->
        bundle
    end
  end

  # The oneOf branch of an envelope whose method enum names `method`.
  defp branch(envelope, method, bundle) do
    bundle
    |> get_in(["definitions", envelope, "oneOf"])
    |> List.wrap()
    |> Enum.find(fn branch ->
      method in (get_in(branch, ["properties", "method", "enum"]) || [])
    end)
  end

  # A request's response: its params definition with Params made Response.
  # Optional params come as anyOf [Params, null].
  defp response_schema(method, direction, bundle) do
    envelope = if direction == :client, do: "ServerRequest", else: "ClientRequest"

    with %{} = branch <- branch(envelope, method, bundle),
         "#" <> _ = ref <- params_ref(get_in(branch, ["properties", "params"])),
         response = String.replace_suffix(ref, "Params", "Response"),
         %{} <- pointer(response, bundle) do
      %{"$ref" => response}
    else
      _ -> nil
    end
  end

  defp params_ref(%{"$ref" => ref}), do: ref
  defp params_ref(%{"anyOf" => options}), do: Enum.find_value(options, &params_ref/1)
  defp params_ref(_params), do: nil

  defp pointer("#/" <> path, bundle) do
    path
    |> String.split("/")
    |> Enum.reduce_while(bundle, fn key, node ->
      case node do
        %{^key => next} -> {:cont, next}
        _ -> {:halt, nil}
      end
    end)
  end

  defp pointer(_ref, _bundle), do: nil

  ## The validator

  # Returns the errors of `value` against `schema` at `path`, a list of keys
  # from the message root.
  defp check(value, schema, path, ctx, bundle)

  defp check(_value, true, _path, _ctx, _bundle), do: []
  defp check(_value, false, path, _ctx, _bundle), do: [at(path, "is not allowed")]

  defp check(value, %{"$ref" => ref} = schema, path, ctx, bundle) do
    case pointer(ref, bundle) do
      nil ->
        [at(path, "names an unknown definition #{ref}")]

      target ->
        check(value, target, path, ctx, bundle) ++
          check(value, Map.delete(schema, "$ref"), path, ctx, bundle)
    end
  end

  defp check(value, schema, path, ctx, bundle) when is_map(schema) do
    ctx = strict_here(ctx, path)

    with [] <- type(value, schema["type"], path),
         [] <- enum(value, schema["enum"], path) do
      Enum.concat([
        object(value, schema, path, ctx, bundle),
        array(value, schema, path, ctx, bundle),
        bounds(value, schema, path),
        all_of(value, schema["allOf"], path, ctx, bundle),
        any_of(value, schema["anyOf"], path, ctx, bundle),
        one_of(value, schema["oneOf"], path, ctx, bundle)
      ])
    end
  end

  defp check(_value, _schema, _path, _ctx, _bundle), do: []

  defp strict_here(%{strict_at: key} = ctx, [key]), do: %{ctx | strict?: true, strict_at: nil}
  defp strict_here(ctx, _path), do: ctx

  defp type(_value, nil, _path), do: []

  defp type(value, types, path) do
    types = List.wrap(types)

    if Enum.any?(types, &type?(value, &1)),
      do: [],
      else: [at(path, "is #{kind(value)}, not #{Enum.join(types, " or ")}")]
  end

  defp type?(value, "object"), do: is_map(value)
  defp type?(value, "array"), do: is_list(value)
  defp type?(value, "string"), do: is_binary(value)

  defp type?(value, "integer"),
    do: is_integer(value) or (is_float(value) and value == trunc(value))

  defp type?(value, "number"), do: is_number(value)
  defp type?(value, "boolean"), do: is_boolean(value)
  defp type?(value, "null"), do: is_nil(value)
  defp type?(_value, _type), do: false

  defp kind(value) when is_map(value), do: "an object"
  defp kind(value) when is_list(value), do: "an array"
  defp kind(value) when is_binary(value), do: "a string"
  defp kind(value) when is_number(value), do: "a number"
  defp kind(value) when is_boolean(value), do: "a boolean"
  defp kind(nil), do: "null"

  defp enum(_value, nil, _path), do: []

  defp enum(value, values, path) do
    if value in values,
      do: [],
      else: [
        at(path, "is #{inspect(value)}, not one of #{Enum.map_join(values, ", ", &inspect/1)}")
      ]
  end

  defp object(value, schema, path, ctx, bundle) when is_map(value) do
    properties = schema["properties"] || %{}

    missing =
      for key <- schema["required"] || [],
          not Map.has_key?(value, key),
          do: at(path ++ [key], "is required")

    declared =
      Enum.flat_map(properties, fn {key, sub} ->
        case Map.fetch(value, key) do
          {:ok, v} -> check(v, sub, path ++ [key], ctx, bundle)
          :error -> []
        end
      end)

    extra =
      value
      |> Map.keys()
      |> Enum.reject(&Map.has_key?(properties, &1))
      |> Enum.flat_map(fn key -> extra(key, value[key], schema, path, ctx, bundle) end)

    missing ++ declared ++ extra
  end

  defp object(_value, _schema, _path, _ctx, _bundle), do: []

  defp extra(key, value, schema, path, ctx, bundle) do
    case Map.fetch(schema, "additionalProperties") do
      {:ok, sub} ->
        check(value, sub, path ++ [key], ctx, bundle)

      :error ->
        # Strict: a key no schema node here declares. A node that splits its
        # keys over allOf, anyOf or oneOf is left to those branches.
        combined? = Enum.any?(~w(allOf anyOf oneOf), &Map.has_key?(schema, &1))

        if ctx.strict? and Map.has_key?(schema, "properties") and not combined?,
          do: [at(path ++ [key], "is not in the schema")],
          else: []
    end
  end

  defp array(value, %{"items" => items}, path, ctx, bundle)
       when is_list(value) and is_map(items) do
    value
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, i} -> check(item, items, path ++ [i], ctx, bundle) end)
  end

  defp array(_value, _schema, _path, _ctx, _bundle), do: []

  defp bounds(value, schema, path) do
    min =
      case schema["minimum"] do
        m when is_number(m) and is_number(value) and value < m -> [at(path, "is below #{m}")]
        _ -> []
      end

    len =
      case schema["minLength"] do
        m when is_integer(m) and is_binary(value) ->
          if String.length(value) < m, do: [at(path, "is shorter than #{m}")], else: []

        _ ->
          []
      end

    min ++ len
  end

  defp all_of(_value, nil, _path, _ctx, _bundle), do: []

  defp all_of(value, schemas, path, ctx, bundle),
    do: Enum.flat_map(schemas, &check(value, &1, path, ctx, bundle))

  defp any_of(_value, nil, _path, _ctx, _bundle), do: []

  defp any_of(value, schemas, path, ctx, bundle) do
    results = Enum.map(schemas, &check(value, &1, path, ctx, bundle))

    if Enum.any?(results, &(&1 == [])),
      do: [],
      else: closest(value, schemas, results, path, bundle)
  end

  defp one_of(_value, nil, _path, _ctx, _bundle), do: []

  defp one_of(value, schemas, path, ctx, bundle) do
    results = Enum.map(schemas, &check(value, &1, path, ctx, bundle))

    case Enum.count(results, &(&1 == [])) do
      1 -> []
      0 -> closest(value, schemas, results, path, bundle)
      n -> [at(path, "matches #{n} alternatives, not exactly one")]
    end
  end

  # The errors of the alternative the value names by its method or type tag,
  # else of the one with the fewest errors.
  defp closest(value, schemas, results, path, bundle) do
    tagged =
      if is_map(value) do
        schemas
        |> Enum.zip(results)
        |> Enum.filter(fn {schema, _errors} -> tag?(value, schema, bundle) end)
      else
        []
      end

    case tagged do
      [{_schema, errors}] ->
        errors

      _ ->
        if Enum.all?(results, &(length(&1) == 1)) and length(results) > 1 do
          [at(path, "matches none of #{length(results)} alternatives")]
        else
          Enum.min_by(results, &length/1)
        end
    end
  end

  defp tag?(value, schema, bundle) do
    schema = resolve(schema, bundle)

    Enum.any?(~w(method type), fn key ->
      Map.has_key?(value, key) and
        value[key] in (get_in(schema, ["properties", key, "enum"]) || [])
    end)
  end

  defp resolve(%{"$ref" => ref}, bundle), do: pointer(ref, bundle) || %{}
  defp resolve(schema, _bundle) when is_map(schema), do: schema
  defp resolve(_schema, _bundle), do: %{}

  defp at([], problem), do: "the message " <> problem
  defp at(path, problem), do: Enum.map_join(path, ".", &to_string/1) <> " " <> problem
end
