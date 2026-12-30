defmodule Ontic.Evals.Layers do
  @moduledoc """
  The layers Ontic hands a session, kept apart (ontic.decision.evals): the
  agent's own text, the writing rule, the house lines, the tools and the
  context.

  A layer is a map with its `name`, its exact `text`, the text's `digest`
  and its size in `bytes`. The layers of the instructions, joined, are the
  instructions byte for byte, since `split/2` only cuts a finished text.
  Everything here is what Ontic sends. What a program loads by itself, such
  as an AGENTS.md or a skill, is no layer, because Ontic cannot prove it.

  `side/2` gives the layers of a start before it happens and `diff/2`
  compares two of them. Neither writes anything or starts a process.
  """

  alias Ontic.Agents.Version
  alias Ontic.Evals.ToolSet
  alias Ontic.Harness.PlanTool
  alias Ontic.Runtime.Launch
  alias Ontic.Tools

  @type name :: :agent | :writing_rule | :house_lines | :tools | :context
  @type layer :: %{
          name: name(),
          text: String.t(),
          digest: String.t(),
          bytes: non_neg_integer()
        }
  @type change :: %{
          name: name(),
          change: :same | :changed | :added | :removed,
          bytes: {non_neg_integer(), non_neg_integer()}
        }

  @doc "The layer `name` with `text`."
  @spec layer(name(), String.t()) :: layer()
  def layer(name, text) do
    digest = :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)
    %{name: name, text: text, digest: digest, bytes: byte_size(text)}
  end

  @doc """
  `instructions` cut at the first place each text of `known` stands, a list
  of `{name, text}`. The rest is the agent's own. It can come in two parts,
  since house lines an agent's text already holds are refreshed where they
  stand. Blank lines between two layers go with the first.
  """
  @spec split(String.t(), [{name(), String.t()}]) :: [layer()]
  def split(instructions, known) do
    known
    |> Enum.reduce([agent: instructions], &cut/2)
    |> Enum.reduce([], &join_blank/2)
    |> Enum.reverse()
    |> Enum.map(fn {name, text} -> layer(name, text) end)
  end

  defp cut({name, known}, parts) do
    Enum.flat_map(parts, fn
      {:agent, text} ->
        case String.split(text, known, parts: 2) do
          [before, rest] -> [{:agent, before}, {name, known}, {:agent, rest}]
          [_whole] -> [{:agent, text}]
        end

      part ->
        [part]
    end)
  end

  defp join_blank({_name, ""}, parts), do: parts

  defp join_blank({:agent, text} = part, [{name, before} | rest] = parts) do
    if String.trim(text) == "", do: [{name, before <> text} | rest], else: [part | parts]
  end

  defp join_blank(part, parts), do: [part | parts]

  @doc """
  The layers a session of `version` starts with, in the order they are sent.
  `version` need not be saved, so a changed text can be tried.

  Options: `:kind` (default `:eval`), `:project` (nil for none) and
  `:context`, the exact context text. The tools are Ontic's own that the
  version grants a session of that kind.
  """
  @spec side(Version.t(), keyword()) :: [layer()]
  def side(%Version{} = version, opts \\ []) do
    kind = Keyword.get(opts, :kind, :eval)
    version = kind |> narrow(version) |> Launch.with_exoterm(kind)
    tools = version |> Tools.list(kind) |> Jason.encode!()
    context = for text <- [opts[:context]], text not in [nil, ""], do: layer(:context, text)

    lines = Launch.layers(version, kind, opts[:project], PlanTool.known?(version))

    lines ++ [layer(:tools, tools) | context]
  end

  defp narrow(:eval, version), do: ToolSet.narrow(version)
  defp narrow(:side_chat, version), do: Tools.Context.side_chat(version)
  defp narrow(_kind, version), do: version

  @doc "What differs from `a` to `b`, one entry for each name in either."
  @spec diff([layer()], [layer()]) :: [change()]
  def diff(a, b) do
    for name <- Enum.uniq(Enum.map(a ++ b, & &1.name)) do
      {before, now} = {text(a, name), text(b, name)}

      %{
        name: name,
        change: change(before, now),
        bytes: {byte_size(before || ""), byte_size(now || "")}
      }
    end
  end

  defp change(same, same), do: :same
  defp change(nil, _now), do: :added
  defp change(_before, nil), do: :removed
  defp change(_before, _now), do: :changed

  @doc "The whole text of the layers called `name`, or nil when there is none."
  @spec text([layer()], name()) :: String.t() | nil
  def text(layers, name) do
    case for(%{name: ^name, text: text} <- layers, do: text) do
      [] -> nil
      texts -> Enum.join(texts)
    end
  end

  @doc """
  About how many tokens `bytes` of text are, at 4 bytes each. An estimate:
  each program counts its own way and none says so before the start.
  """
  @spec tokens(non_neg_integer()) :: non_neg_integer()
  def tokens(bytes), do: div(bytes + 3, 4)
end
