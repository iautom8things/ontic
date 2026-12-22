defmodule Ontic.Mcp.Policy do
  @moduledoc "Only the operator's explicit reads can appear in a model session."

  def read?(%{receipt: receipt} = mount, tool),
    do: valid_name?(receipt) and tool != receipt and approved_read?(mount, tool)

  def read?(mount, tool), do: approved_read?(mount, tool)

  def valid_writes?([]), do: true
  def valid_writes?([name | rest]), do: valid_name?(name) and valid_writes?(rest)
  def valid_writes?(_), do: false

  def valid_name?(name) do
    is_binary(name) and String.valid?(name) and String.trim(name) != "" and
      not String.contains?(name, ["\0", "\r", "\n"])
  end

  def write?(%{writes: writes, receipt: receipt} = mount, tool)
      when is_list(writes) and is_binary(tool),
      do: approved_read?(mount, receipt) and tool in writes

  def write?(_, _), do: false

  defp approved_read?(%{reads: reads} = mount, tool)
       when is_non_struct_map(mount) and is_non_struct_map(reads) and is_binary(tool) do
    writes = Map.get(mount, :writes, [])

    valid_writes?(writes) and valid_name?(tool) and tool not in writes and
      not Ontic.Holds.Draft.outbound_tool?(tool) and valid_schema?(Map.get(reads, tool))
  end

  defp approved_read?(_, _), do: false

  defp valid_schema?(schema) when is_non_struct_map(schema) do
    Phoenix.json_library().encode_to_iodata!(schema)
    true
  rescue
    _ -> false
  end

  defp valid_schema?(_), do: false
end
