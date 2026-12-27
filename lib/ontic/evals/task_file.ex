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
    paths =
      dir
      |> Path.join("*.md")
      |> Path.wildcard()
      |> Enum.reject(&(Path.basename(&1) == "README.md"))

    collect(paths, fn path ->
      with {:ok, task} <- read(path), do: {:ok, {Path.basename(path, ".md"), task}}
    end)
  end

  @doc "The task in the file at `path`."
  @spec read(Path.t()) :: {:ok, t()} | {:error, String.t()}
  def read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, task} <- parse(text) do
      {:ok, task}
    else
      {:error, reason} when is_atom(reason) -> {:error, "#{path}: #{:file.format_error(reason)}"}
      {:error, reason} -> {:error, "#{path}: #{reason}"}
    end
  end

  @doc "The task written in `text`."
  @spec parse(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(text) do
    [{_, head} | sections] = split(text, "## ")
    names = Enum.map(sections, &elem(&1, 0))
    sections = Map.new(sections)

    with :ok <- known(names),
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
         today: sections["Text today"],
         changed: sections["Text changed"],
         prompt: prompt,
         files: files,
         stand_ins: stand_ins,
         came_up: came_up,
         main_check: main_check,
         never: never,
         expect: expect
       }}
    end
  end

  # The parts of `text` under each heading that starts with `mark`, in order,
  # after what stands before the first one. A line inside a fence is no heading.
  defp split(text, mark) do
    {parts, _fenced?} =
      text
      |> String.split(["\r\n", "\n"])
      |> Enum.reduce({[{nil, []}], false}, fn line, {[{name, lines} | rest] = parts, fenced?} ->
        if not fenced? and String.starts_with?(line, mark),
          do: {[{line |> String.replace_prefix(mark, "") |> String.trim(), []} | parts], false},
          else: {[{name, [line | lines]} | rest], fenced? != String.starts_with?(line, "```")}
      end)

    for {name, lines} <- Enum.reverse(parts),
        do: {name, lines |> Enum.reverse() |> Enum.join("\n") |> String.trim()}
  end

  defp known(names) do
    case {names -- @sections, names -- Enum.uniq(names)} do
      {[], []} -> :ok
      {[name | _], _} -> {:error, ~s(unknown heading "#{name}")}
      {[], [name | _]} -> {:error, ~s(heading "#{name}" stands twice)}
    end
  end

  defp title("# " <> head) do
    [title | about] = String.split(head, "\n", parts: 2)
    {:ok, String.trim(title), about |> Enum.join() |> String.trim()}
  end

  defp title(_head), do: {:error, "the first line must be the title, # and a few words"}

  defp required(sections, name) do
    case sections[name] do
      text when text in [nil, ""] -> {:error, ~s("#{name}" is missing)}
      text -> {:ok, text}
    end
  end

  defp files(nil), do: {:ok, %{}}

  defp files(text) do
    [_before | files] = split(text, "### ")

    with {:ok, files} <- collect(files, &file/1), do: {:ok, Map.new(files)}
  end

  defp file({path, body}) do
    with {:ok, path} <- inside(path) do
      case Regex.run(~r/\A```[^\n]*\n(.*?)```\z/s, body) do
        [_, contents] -> {:ok, {path, contents}}
        nil -> {:error, "file #{path} needs one fenced block"}
      end
    end
  end

  defp stand_ins(nil), do: {:ok, []}

  defp stand_ins(text) do
    [_before | answers] = split(text, "### ")
    collect(answers, &stand_in/1)
  end

  defp stand_in({head, body}) do
    with [_, tool | text] <- Regex.run(~r/\A(\S+)(?: when "(.+)")?\z/, head),
         [_, json] <- Regex.run(~r/\A```[^\n]*\n(.*?)```\z/s, body),
         {:ok, %{} = answer} <- Jason.decode(json) do
      {:ok, %{tool: tool, when: List.first(text), answer: answer}}
    else
      _slip -> {:error, "stand-in #{head} needs one fenced JSON object"}
    end
  end

  defp main_check(text) do
    case checks(text) do
      {:ok, [check]} -> {:ok, check}
      {:ok, _none_or_more} -> {:error, ~s("Main check" needs exactly one check)}
      error -> error
    end
  end

  defp checks(nil), do: {:ok, []}

  defp checks(text) do
    text
    |> String.split(~r/\s*\n/, trim: true)
    |> collect(fn
      "- " <> line -> with({:ok, check} <- check(line), do: {:ok, {line, check}})
      line -> {:error, ~s(a check starts with "- ": #{line})}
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

  defp needs(nil), do: {:ok, []}

  defp needs(text) do
    text
    |> String.split(~r/\s*\n/, trim: true)
    |> collect(fn
      "- " <> need when need in ~w(fence stand_ins) -> {:ok, need}
      line -> {:error, "unknown need: #{line}"}
    end)
  end

  defp word(nil, _words, default), do: {:ok, default}

  defp word(text, words, _default) do
    with :error <- Map.fetch(words, text) do
      {:error, "#{text} is none of: #{words |> Map.keys() |> Enum.join(", ")}"}
    end
  end

  defp collect(items, fun) do
    items
    |> Enum.reduce_while([], fn item, done ->
      case fun.(item) do
        {:ok, value} -> {:cont, [value | done]}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> then(&if is_list(&1), do: {:ok, Enum.reverse(&1)}, else: &1)
  end
end
