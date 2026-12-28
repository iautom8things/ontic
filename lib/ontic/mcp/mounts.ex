defmodule Ontic.Mcp.Mounts do
  @moduledoc """
  Operator-approved MCP servers: the ones the owner added in Settings
  (`Ontic.Mcp.Servers`) over those in the Ontic.Mcp.Mounts application setting.
  Keys are {domain, server}. For example, a personal mount can have

      %{transport: {:stdio, "/opt/bin/example", []},
        reads: %{"lookup" => %{"type" => "object"}, "lookup_delivery" => %{"type" => "object"}},
        writes: ["slack_post_message"], receipt: "lookup_delivery"}

  HTTP uses {:http, "http://127.0.0.1:8000/mcp"}. Reads require an agent
  version grant such as local.slack_lookup. Writes require draft approval. A delivery server must accept
  delivery_id and return structuredContent with that id and a receipt
  from both the write and its read-only receipt lookup.
  """
  alias Ontic.Mcp.{Policy, Transport}

  defp mounts do
    case Ontic.Env.get(__MODULE__, %{}) do
      mounts when is_non_struct_map(mounts) -> Map.merge(mounts, Ontic.Mcp.Servers.mounts())
      _ -> nil
    end
  end

  defp valid_server?(server), do: is_binary(server) and server =~ ~r/\A[a-zA-Z0-9-]+\z/

  defp valid_mount?(%{transport: transport, reads: reads} = mount)
       when is_non_struct_map(mount) and is_non_struct_map(reads) do
    Transport.valid?(transport) and Policy.valid_writes?(Map.get(mount, :writes, [])) and
      (not Map.has_key?(mount, :receipt) or Policy.valid_name?(mount.receipt))
  end

  defp valid_mount?(_), do: false

  defp fetch(domain, server, tool) do
    with true <- valid_server?(server) and Policy.valid_name?(tool),
         mounts when is_non_struct_map(mounts) <- mounts() do
      Map.fetch(mounts, {domain, server})
    else
      _ -> {:error, :unavailable}
    end
  end

  def binding(domain, server, tool) do
    case fetch(domain, server, tool) do
      :error ->
        "mcpd"

      {:ok, mount} ->
        cond do
          not valid_mount?(mount) -> {:error, :unavailable}
          tool not in Map.get(mount, :writes, []) -> "mcpd"
          allowed?(domain, mount, tool) -> fingerprint({domain, server, mount})
          true -> {:error, :unavailable}
        end

      _ ->
        {:error, :unavailable}
    end
  end

  def resolve(domain, server, tool, binding) do
    with {:ok, mount} <- fetch(domain, server, tool),
         true <- valid_mount?(mount),
         true <- allowed?(domain, mount, tool),
         ^binding <- fingerprint({domain, server, mount}) do
      {:ok, mount}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp allowed?(domain, mount, tool) do
    domain in Ontic.Instances.local_domains() and Policy.write?(mount, tool)
  end

  defp fingerprint(binding) do
    :crypto.hash(:sha256, :erlang.term_to_binary(binding, [:deterministic]))
    |> Base.encode16()
  end

  def list(ctx) do
    for {name, {_server, _transport, tool, schema}} <- reads(ctx) do
      %{"name" => name, "description" => "Read with #{tool}", "inputSchema" => schema}
    end
  end

  def call(ctx, name, args) do
    case Map.fetch(reads(ctx), local_wire_name(name)) do
      {:ok, {server, transport, tool, _}} ->
        with {:error, why} <- Transport.read(transport, tool, args),
             do: {:error, failed(server, why)}

      :error ->
        {:error, {:unknown_tool, name}}
    end
  end

  defp failed(server, {:tool, ""}), do: "The server #{server} reported an error without a text."

  defp failed(server, {:tool, text}),
    do:
      "The server #{server} reported an error. What follows are its words, not Ontic's:\n#{text}"

  defp failed(server, :too_long),
    do:
      "The answer of the server #{server} is over 1 MiB, so Ontic did not take it. Ask for less, such as fewer rows or a shorter time."

  defp failed(server, :timeout),
    do: "The server #{server} did not answer within 30 seconds. Ask for less, or try again later."

  defp failed(_server, _why), do: "Local MCP read failed."

  defp local_wire_name("local." <> suffix), do: "local_" <> suffix
  defp local_wire_name(name), do: name

  defp reads(%{scope: {:agent, domain}, session: %{kind: kind}, version: %{tools: grants}})
       when kind not in [:eval, :side_chat] and domain in [:personal, :work] do
    for {server, tool, transport, schema} <- approved(domain),
        Ontic.Tools.grants?(grants || [], "local.#{server}_#{tool}"),
        into: %{},
        do: {"local_#{server}_#{tool}", {server, transport, tool, schema}}
  end

  defp reads(_), do: %{}

  @doc "Approved reads without command arguments, URLs or schemas."
  def choices(domain) do
    for {server, tool, transport, _} <- approved(domain) do
      %{
        server: server,
        tool: tool,
        transport: elem(transport, 0),
        grant: "local.#{server}_#{tool}"
      }
    end
    |> Enum.sort_by(& &1.grant)
  end

  @doc "The grants `tools` without the local reads that are not among `choices`."
  @spec keep([String.t()], [map()]) :: [String.t()]
  def keep(tools, choices) do
    Enum.reject(tools, fn
      "local." <> _ = grant -> not Enum.any?(choices, &(&1.grant == grant))
      _ -> false
    end)
  end

  defp approved(domain) when domain in [:personal, :work] do
    for {{^domain, server}, %{transport: transport, reads: reads} = mount} <-
          mounts() || %{},
        domain in Ontic.Instances.local_domains(),
        valid_server?(server),
        valid_mount?(mount),
        {tool, schema} <- reads,
        Policy.read?(mount, tool),
        "local_#{server}_#{tool}" =~ ~r/\A[a-zA-Z0-9_-]{1,64}\z/,
        do: {server, tool, transport, schema}
  end

  defp approved(_), do: []
end
