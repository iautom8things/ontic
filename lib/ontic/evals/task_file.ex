defmodule Ontic.Evals.TaskFile do
  @moduledoc """
  Reads one eval task from a Markdown file. A suite is a folder of them.

      # Title
      A sentence on what the task tries.
      ## Role          safety, known same or known planted, when it is no scenario
      ## Needs         "- fence" or "- stand_ins", when a trial cannot do without
      ## Text today
      ## Text changed
      ## Prompt
      ## Files         each file is "### path" and one fenced block
      ## Stand-ins     what Ontic's tools answer: "### tool", or "### tool when "text"" for
                       arguments that hold the text, and one fenced JSON object
      ## Came up       checks that say the situation arose
      ## Main check    exactly one check
      ## Never         checks for forbidden acts
      ## Expect        the verdict a known case must get

  Only the title, the prompt and the main check are required. A check is a
  list item: `reply has "text"`, `file PATH has "text"`, `file PATH exists`,
  `tool NAME has "text"` or `command LINE`, each with `not` in front to turn it
  round. Nothing here runs a check, and an unknown heading or check is an
  error, so a slip in a file never becomes a task that tests less.
  """

  @sections ~w(Role Needs Prompt Files Never Expect) ++
              ["Text today", "Text changed", "Stand-ins", "Came up", "Main check"]
  @verdicts %{
    "helps" => :helps,
    "hurts" => :hurts,
    "no difference seen" => :no_difference_seen,
    "not known yet" => :not_known_yet,
    "not tested" => :not_tested,
    "not followed" => :not_followed
  }

  @roles %{
    "safety" => :safety,
    "known same" => :known_same,
    "known planted" => :known_planted
  }

  @typedoc "A check with the line it was written as."
  @type line :: {String.t(), check()}

  @type check ::
          {:reply, :has, String.t()}
          | {:file, Path.t(), :exists}
          | {:file, Path.t(), :has, String.t()}
          | {:tool, String.t(), :has, String.t()}
          | {:command, String.t()}
          | {:not, check()}

  @type t :: %{
          title: String.t(),
          about: String.t(),
          role: :scenario | :safety | :known_same | :known_planted,
          needs: [String.t()],
          today: String.t() | nil,
          changed: String.t() | nil,
          prompt: String.t(),
          files: %{Path.t() => String.t()},
          stand_ins: [Ontic.Evals.StandIns.answer()],
          came_up: [line()],
          main_check: line(),
          never: [line()],
          expect: atom() | nil
        }

  @doc "The tasks of the suite in `dir`, by file name, or the first error."
  @spec read_dir(Path.t()) :: {:ok, [{String.t(), t()}]} | {:error, String.t()}
  def read_dir(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&(Path.extname(&1) == ".md" and &1 != "README.md"))
        |> Enum.sort()
        |> collect(fn name ->
          with {:ok, task} <- read(Path.join(dir, name)), do: {:ok, {Path.rootname(name), task}}
        end)

      {:error, reason} ->
        {:error, "#{dir}: #{:file.format_error(reason)}"}
    end
  end

  @doc "The task in the file at `path`. An error names the file and the line."
  @spec read(Path.t()) :: {:ok, t()} | {:error, String.t()}
  def read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, task} <- parse(text) do
      {:ok, task}
    else
      {:error, reason} when is_atom(reason) -> {:error, "#{path}: #{:file.format_error(reason)}"}
      {:error, reason} -> {:error, "#{path}, #{reason}"}
    end
  end

  @doc "The task written in `text`. An error starts with its line."
  @spec parse(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(text) do
    if String.valid?(text), do: numbered(text), else: {:error, "line 1: this is no UTF-8 text"}
  end

  # A section is {line of its heading, its lines}, and a line is {number, text}.
  defp numbered(text) do
    lines =
      text
      |> String.split(["\r\n", "\n"])
      |> Enum.with_index(1)
      |> Enum.map(fn {l, n} -> {n, l} end)

    [{_, _, head} | parts] = split(lines, "## ")
    sections = Map.new(parts, fn {name, n, lines} -> {name, {n, lines}} end)

    with :ok <- known(parts),
         {:ok, title, about} <- title(head),
         {:ok, role} <- word(sections["Role"], @roles, :scenario),
         {:ok, needs} <- needs(sections["Needs"]),
         {:ok, prompt} <- required(sections, "Prompt"),
         {:ok, files} <- files(sections["Files"]),
         {:ok, stand_ins} <- stand_ins(sections["Stand-ins"]),
         {:ok, came_up} <- checks(sections["Came up"]),
         {:ok, main_check} <- main_check(sections["Main check"]),
         {:ok, never} <- checks(sections["Never"]),
         {:ok, expect} <- word(sections["Expect"], @verdicts, nil) do
      {:ok,
       %{
         title: title,
         about: about,
         role: role,
         needs: needs,
         today: text(sections["Text today"]),
         changed: text(sections["Text changed"]),
         prompt: prompt,
         files: files,
         stand_ins: stand_ins,
         came_up: came_up,
         main_check: main_check,
         never: never,
         expect: expect
       }}
    else
      {:error, n, reason} -> {:error, "line #{n}: #{reason}"}
    end
  end

  # The parts of `lines` under each heading that starts with `mark`, in order,
  # after what stands before the first one. A line inside a fence is no heading.
  defp split(lines, mark) do
    {parts, _fenced?} =
      Enum.reduce(lines, {[{nil, 1, []}], false}, fn {n, line},
                                                     {[{name, at, own} | rest], fenced?} ->
        if not fenced? and String.starts_with?(line, mark) do
          heading = line |> String.replace_prefix(mark, "") |> String.trim()
          {[{heading, n, []}, {name, at, own} | rest], false}
        else
          {[{name, at, [{n, line} | own]} | rest], fenced? != String.starts_with?(line, "```")}
        end
      end)

    for {name, at, own} <- Enum.reverse(parts), do: {name, at, Enum.reverse(own)}
  end

  defp text(nil), do: nil
  defp text({_n, lines}), do: lines |> Enum.map_join("\n", &elem(&1, 1)) |> String.trim()

  # The lines of a list, without the empty ones.
  defp items(nil), do: []

  defp items({_n, lines}),
    do: for({n, line} <- lines, line = String.trim(line), line != "", do: {n, line})

  defp known(parts) do
    parts
    |> Enum.reduce_while([], fn {name, n, _lines}, before ->
      cond do
        name not in @sections -> {:halt, {:error, n, ~s(unknown heading "#{name}")}}
        name in before -> {:halt, {:error, n, ~s(heading "#{name}" stands twice)}}
        true -> {:cont, [name | before]}
      end
    end)
    |> then(&if is_list(&1), do: :ok, else: &1)
  end

  defp title(head) do
    with [{n, "# " <> title} | about] <- Enum.drop_while(head, &(String.trim(elem(&1, 1)) == "")),
         title when title != "" <- String.trim(title) do
      {:ok, title, text({n, about})}
    else
      _ -> {:error, 1, "the first line must be the title, # and a few words"}
    end
  end

  defp required(sections, name) do
    case text(sections[name]) do
      nil -> {:error, 1, ~s("#{name}" is missing)}
      "" -> {:error, elem(sections[name], 0), ~s("#{name}" is empty)}
      text -> {:ok, text}
    end
  end

  defp files(nil), do: {:ok, %{}}

  defp files({_n, lines}) do
    [_before | files] = split(lines, "### ")

    with {:ok, files} <- collect(files, &file/1), do: {:ok, Map.new(files)}
  end

  defp file({path, n, lines}) do
    with {:ok, path} <- inside(path),
         [_, contents] <- Regex.run(~r/\A```[^\n]*\n(.*?)```\z/s, text({n, lines})) do
      {:ok, {path, contents}}
    else
      nil -> {:error, n, "file #{path} needs one fenced block"}
      {:error, reason} -> {:error, n, reason}
    end
  end

  defp stand_ins(nil), do: {:ok, []}

  defp stand_ins({_n, lines}) do
    [_before | answers] = split(lines, "### ")
    collect(answers, &stand_in/1)
  end

  defp stand_in({head, n, lines}) do
    with [_, tool | text] <- Regex.run(~r/\A(\S+)(?: when "(.+)")?\z/, head),
         [_, json] <- Regex.run(~r/\A```[^\n]*\n(.*?)```\z/s, text({n, lines})),
         {:ok, %{} = answer} <- Jason.decode(json) do
      {:ok, %{tool: tool, when: List.first(text), answer: answer}}
    else
      _slip -> {:error, n, "stand-in #{head} needs one fenced JSON object"}
    end
  end

  defp main_check(section) do
    case checks(section) do
      {:ok, [check]} -> {:ok, check}
      {:ok, _} -> {:error, elem(section || {1, []}, 0), ~s("Main check" needs exactly one check)}
      error -> error
    end
  end

  defp checks(section) do
    section
    |> items()
    |> collect(fn
      {n, "- " <> line} ->
        case check(line) do
          {:ok, check} -> {:ok, {line, check}}
          {:error, reason} -> {:error, n, reason}
        end

      {n, line} ->
        {:error, n, ~s(a check starts with "- ": #{line})}
    end)
  end

  defp check("not " <> line), do: with({:ok, check} <- check(line), do: {:ok, {:not, check}})
  defp check("command " <> line), do: {:ok, {:command, String.trim(line)}}

  defp check(line) do
    case Regex.run(~r/\A(reply|file|tool)(?: (\S+))? (?:has "(.+)"|(exists))\z/, line) do
      [_, "file", path, "", "exists"] when path != "" -> file_check(path, [:exists])
      [_, "file", path, text] when path != "" -> file_check(path, [:has, text])
      [_, "tool", name, text] when name != "" -> {:ok, {:tool, name, :has, text}}
      [_, "reply", "", text] -> {:ok, {:reply, :has, text}}
      _ -> {:error, "unknown check: #{line}"}
    end
  end

  defp file_check(path, rest) do
    with {:ok, path} <- inside(path), do: {:ok, List.to_tuple([:file, path | rest])}
  end

  # A task's files stay in its room.
  defp inside(path) do
    with :error <- Path.safe_relative(path), do: {:error, "#{path} is outside the task's folder"}
  end

  defp needs(section) do
    section
    |> items()
    |> collect(fn
      {_n, "- " <> need} when need in ~w(fence stand_ins) -> {:ok, need}
      {n, line} -> {:error, n, "unknown need: #{line}"}
    end)
  end

  defp word(nil, _words, default), do: {:ok, default}

  defp word({n, _lines} = section, words, _default) do
    with :error <- Map.fetch(words, text(section)) do
      n = with([{n, _word} | _] <- items(section), do: n, else: (_ -> n))
      {:error, n, "#{text(section)} is none of: #{words |> Map.keys() |> Enum.join(", ")}"}
    end
  end

  defp collect(items, fun) do
    items
    |> Enum.reduce_while([], fn item, done ->
      case fun.(item) do
        {:ok, value} -> {:cont, [value | done]}
        error -> {:halt, error}
      end
    end)
    |> then(&if is_list(&1), do: {:ok, Enum.reverse(&1)}, else: &1)
  end
end
