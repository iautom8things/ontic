defmodule Ontic.OwnServers.Toml do
  @moduledoc """
  Reads what a TOML file sets, as far as `Ontic.OwnServers.Codex` needs it to tell whether
  what the file says of one server changed.

  Each value comes with the whole path of its key, however the file spells that: as a table, a
  dotted key, a quoted one or an inline table. A value stays as it is written, so a blank line
  in a text over several lines counts. Comments and the space between values do not.
  """

  # Texts over several lines first, since they start as an empty one does.
  @token ~r/\A(?:
      (?<space>[\ \t]++|\#[^\n]*+)
    | (?<line>\r?\n)
    | (?<long>"""(?:[^"\\]++|\\.|"(?!""))*+"""(?:"{0,2})|'''.*?'''(?:'{0,2}))
    | (?<text>"(?:[^"\\\n]++|\\[^\n])*+"|'[^'\n]*+')
    | (?<mark>[\[\]{}=,.])
    | (?<bare>[^\s\[\]{}=,.\#"']++)
  )/xs

  @type path :: [String.t()]

  @doc "Every value of `text` with its path, or `:error` for a text that is no TOML."
  @spec values(String.t()) :: {:ok, [{path(), term()}]} | :error
  def values(text) do
    {:ok, text |> tokens([]) |> statements([], [])}
  catch
    :no_toml -> :error
  end

  defp tokens("", found), do: Enum.reverse(found)

  defp tokens(text, found) do
    with %{} = names <- Regex.named_captures(@token, text),
         {kind, token} <- Enum.find(names, fn {_kind, token} -> token != "" end) do
      rest = binary_part(text, byte_size(token), byte_size(text) - byte_size(token))

      case kind do
        "space" -> tokens(rest, found)
        "line" -> tokens(rest, [:line | found])
        "mark" -> tokens(rest, [token | found])
        "long" -> tokens(rest, [{:long, token} | found])
        "text" -> tokens(rest, [{:text, token} | found])
        "bare" -> tokens(rest, [{:bare, token} | found])
      end
    else
      _none -> throw(:no_toml)
    end
  end

  ## Statements

  defp statements([], _table, found), do: found |> Enum.reverse() |> Enum.concat()
  defp statements([:line | rest], table, found), do: statements(rest, table, found)

  defp statements(["[", "[" | rest], _table, found) do
    case key(rest) do
      {path, ["]", "]" | rest]} -> rest |> line_end() |> statements(path, found)
      _open -> throw(:no_toml)
    end
  end

  defp statements(["[" | rest], _table, found) do
    case key(rest) do
      {path, ["]" | rest]} -> rest |> line_end() |> statements(path, found)
      _open -> throw(:no_toml)
    end
  end

  defp statements(tokens, table, found) do
    {values, rest} = pair(tokens, table)
    rest |> line_end() |> statements(table, [values | found])
  end

  defp line_end([]), do: []
  defp line_end([:line | rest]), do: rest
  defp line_end(_more), do: throw(:no_toml)

  defp pair(tokens, table) do
    case key(tokens) do
      {path, ["=" | rest]} -> value(rest, table ++ path)
      _no_value -> throw(:no_toml)
    end
  end

  ## Keys

  defp key([part | rest]) do
    name = name(part)

    case rest do
      ["." | rest] ->
        {names, rest} = key(rest)
        {[name | names], rest}

      rest ->
        {[name], rest}
    end
  end

  defp key([]), do: throw(:no_toml)

  defp name({:bare, name}), do: name
  defp name({:text, "'" <> text}), do: binary_part(text, 0, byte_size(text) - 1)

  # JSON has the escapes of TOML but for a few that no name needs.
  defp name({:text, text}) do
    case Jason.decode(text) do
      {:ok, name} -> name
      {:error, _odd} -> throw(:no_toml)
    end
  end

  defp name(_no_name), do: throw(:no_toml)

  ## Values

  defp value(["{" | rest], path), do: rest |> lines() |> inline(path, [])

  defp value(["[" | rest], path) do
    {array, rest} = array(rest, 1, [])
    {[{path, array}], rest}
  end

  defp value([{kind, text} | rest], path) when kind in [:text, :long],
    do: {[{path, text}], rest}

  # A number or a date can have a dot or a space in it.
  defp value(tokens, path) do
    case Enum.split_while(tokens, &(&1 == "." or match?({:bare, _}, &1))) do
      {[_ | _] = plain, rest} -> {[{path, plain}], rest}
      {[], _rest} -> throw(:no_toml)
    end
  end

  defp inline(["}" | rest], path, []), do: {[{path, :empty}], rest}
  defp inline(["}" | rest], _path, found), do: {found |> Enum.reverse() |> Enum.concat(), rest}

  defp inline(tokens, path, found) do
    {values, rest} = pair(tokens, path)

    case lines(rest) do
      ["," | rest] -> rest |> lines() |> inline(path, [values | found])
      ["}" | _] = rest -> inline(rest, path, [values | found])
      _open -> throw(:no_toml)
    end
  end

  defp lines(tokens), do: Enum.drop_while(tokens, &(&1 == :line))

  defp array(["]" | rest], 1, found), do: {Enum.reverse(["]" | found]), rest}
  defp array([:line | rest], depth, found), do: array(rest, depth, found)

  defp array([open | rest], depth, found) when open in ["[", "{"],
    do: array(rest, depth + 1, [open | found])

  defp array([close | rest], depth, found) when close in ["]", "}"] and depth > 1,
    do: array(rest, depth - 1, [close | found])

  defp array([token | rest], depth, found) when token != "}",
    do: array(rest, depth, [token | found])

  defp array(_open, _depth, _found), do: throw(:no_toml)
end
