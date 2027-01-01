defmodule Ontic.ImageGen.Runner do
  @moduledoc """
  Makes one image on a backend's own subscription (ontic.tools.generate_image):
  one headless, single-turn run of the harness's CLI with its built-in image
  tool, in an empty folder of its own under `state/image_gen`, stopped after
  five minutes, and the folder removed when the run ends. Each runs on the
  profile's home (`Ontic.Runtime.Profiles.fetch/2`) with an agent shell's
  variables unset, and reaches no MCP server, Ontic's or the profile's:

    * Codex runs `exec --ephemeral --ignore-user-config` with
      `image_generation` on, apps off and the reference images attached.
      The profile's `config.toml`, with its MCP servers, does not load;
      its login still does.
    * Grok runs `-p` with only `image_gen` and `image_edit`, and
      `--deny MCPTool(*)`, which wins over `--always-approve` and any allow
      rule, so no MCP tool of the profile's or Claude config runs.
      Every secret-env name is unset, as for a Grok session, since Grok
      has no agent shim.

  The image is the newest image file the run left in its folder; else an
  image path its output names (Codex's `savedPath`, Grok's saved file)
  that is a plain file under the profile's home, made during the run and
  not one `Ontic.Tools.Thread.secret?/1` refuses; else the newest image in
  the folder that Codex keeps for the run's own thread under that home,
  since it may neither copy nor name it; else Codex's inline base64
  `result`. Any other path its output names, such as one an echoed
  prompt carries, is never read. This is Ontic's own process, not an
  agent's shell, so `Ontic.Runtime.Gate` does not apply to it.
  """
  alias Ontic.Harness.Codex
  alias Ontic.House.Runner, as: Exec
  alias Ontic.Runtime.{Launch, Profiles}
  alias Ontic.Tools.Thread

  @timeout to_timeout(minute: 5)
  @image_exts ~w(.png .jpg .jpeg .webp .gif)
  # Characters that end a path in the output. Splitting on them is linear,
  # where a path regex backtracks quadratically over Codex's base64 result.
  @path_breaks ~r{[\s"'\\<>|*?]+}
  @trailing_punctuation ~r{[.,;:)\]]+\z}

  @type request :: %{
          required(:prompt) => String.t(),
          optional(:references) => [Path.t()],
          optional(:aspect_ratio) => String.t() | nil,
          optional(:transparent_background) => boolean() | nil
        }

  @callback run(Ontic.ImageGen.backend(), request()) :: {:ok, binary()} | {:error, String.t()}

  @doc """
  Runs `backend` once on `request`: `{:ok, bytes}` of the image it made, or
  `{:error, words}`. The run's folder is gone either way.
  """
  @spec run(Ontic.ImageGen.backend(), request()) :: {:ok, binary()} | {:error, String.t()}
  def run(%{harness: harness, profile: profile} = backend, request) do
    dir = Path.join([Ontic.Paths.state_dir(), "image_gen", Ecto.UUID.generate()])
    File.mkdir_p!(dir)
    since = System.os_time(:second)

    try do
      with {:ok, exe} <- Launch.executable(harness),
           {:ok, home} <- Profiles.fetch(harness, profile),
           {:ok, stdout} <-
             Exec.exec(
               [exe | argv(backend, request)],
               stdin(harness, request),
               dir,
               env(harness, home),
               @timeout
             ),
           {:ok, bytes} <- found(dir, stdout, %{home: home.home, since: since}) do
        {:ok, bytes}
      else
        {:error, reason} ->
          {:error, "#{label(harness)} on #{profile} made no image: #{words(reason)}"}
      end
    after
      File.rm_rf(dir)
    end
  end

  @doc "The argv after the executable for `backend` making `request`."
  @spec argv(Ontic.ImageGen.backend(), request()) :: [String.t()]
  def argv(%{harness: :codex} = backend, request) do
    images = Enum.flat_map(Map.get(request, :references, []), &["-i", &1])

    ~w(exec --ephemeral --ignore-user-config --skip-git-repo-check --color never --json) ++
      ["-s", "workspace-write", "-c", ~s(approval_policy="never"), "-c", "mcp_servers={}"] ++
      ["-c", "features.apps=false", "-c", "features.image_generation=true"] ++
      ["-c", "check_for_update_on_startup=false"] ++
      model(backend) ++ images ++ ["-"]
  end

  def argv(%{harness: :grok} = backend, request) do
    ~w(--output-format streaming-json --always-approve --no-memory --no-subagents) ++
      ["--tools", "image_gen,image_edit", "--deny", "MCPTool(*)", "--max-turns", "4"] ++
      model(backend) ++ ["-p", prompt(request)]
  end

  defp model(%{model: model}) when is_binary(model) and model != "", do: ["--model", model]
  defp model(_backend), do: []

  # Codex reads its prompt on stdin; Grok takes it in argv.
  defp stdin(:codex, request), do: prompt(request)
  defp stdin(_harness, _request), do: ""

  @doc "The prompt each CLI gets: make exactly one image, save it here, and stop."
  @spec prompt(request()) :: String.t()
  def prompt(request) do
    refs =
      case Map.get(request, :references, []) do
        [] -> nil
        paths -> "Start from these images: #{Enum.join(paths, ", ")}."
      end

    shape =
      [
        request[:aspect_ratio] && "Aspect ratio #{request.aspect_ratio}.",
        request[:transparent_background] == true && "Use a transparent background."
      ]
      |> Enum.filter(&is_binary/1)

    Enum.join(
      [
        "Make exactly one image with your built-in image generation tool, save it in the working folder, then stop. Do not run anything else and do not describe it.",
        refs
        | shape
      ]
      |> Enum.reject(&is_nil/1),
      " "
    ) <> "\n\nThe image: " <> request.prompt
  end

  @doc """
  The bytes of the image a run made: the newest image file in `dir`; else
  the last image path `stdout` names that is a plain file under `run.home`,
  changed at or after `run.since` (Unix seconds) and not a secret path;
  else the newest such file that Codex kept for the run's thread; else the last inline base64 `result` of a Codex image item.
  """
  @spec found(Path.t(), String.t(), %{home: Path.t() | nil, since: integer()}) ::
          {:ok, binary()} | {:error, String.t()}
  def found(dir, stdout, run) do
    with nil <- in_dir(dir),
         nil <- named(stdout, run),
         nil <- kept(stdout, run) do
      inline(stdout)
    else
      path -> read(path)
    end
  end

  defp in_dir(dir) do
    dir
    |> File.ls!()
    |> Enum.map(&Path.join(dir, &1))
    |> Enum.filter(&image_file?/1)
    |> newest()
  end

  defp newest(paths), do: Enum.max_by(paths, &File.stat!(&1, time: :posix).mtime, fn -> nil end)

  # Codex keeps each image in generated_images/THREAD and says its thread in the first event.
  defp kept(_stdout, %{home: nil}), do: nil

  defp kept(stdout, %{home: home} = run) do
    with [_all, id] <-
           Regex.run(~r/"type":"thread\.started","thread_id":"([0-9a-f-]{36})"/, stdout),
         dir = Path.join([home, "generated_images", id]),
         {:ok, names} <- File.ls(dir) do
      names |> Enum.map(&Path.join(dir, &1)) |> Enum.filter(&made_by_run?(&1, run)) |> newest()
    else
      _none -> nil
    end
  end

  # Each word of the output that holds a `/` and ends in an image
  # extension, past any closing punctuation, names the path from its first `/`.
  defp named(stdout, run) do
    stdout
    |> String.replace("\\/", "/")
    |> String.split(@path_breaks, trim: true)
    |> Enum.flat_map(fn word ->
      word = Regex.replace(@trailing_punctuation, word, "")

      with true <- String.downcase(Path.extname(word)) in @image_exts,
           [_before, rest] <- String.split(word, "/", parts: 2) do
        ["/" <> rest]
      else
        _ -> []
      end
    end)
    |> Enum.filter(&made_by_run?(&1, run))
    |> List.last()
  end

  defp read(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, "its image could not be read: #{:file.format_error(reason)}"}
    end
  end

  defp image_file?(path) do
    String.downcase(Path.extname(path)) in @image_exts and
      match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  defp made_by_run?(_path, %{home: nil}), do: false

  defp made_by_run?(path, %{home: home, since: since}) do
    path = Path.expand(path)
    home = Path.expand(home)

    String.starts_with?(path, home <> "/") and image_file?(path) and not Thread.secret?(path) and
      match?({:ok, %File.Stat{mtime: mtime}} when mtime >= since, File.stat(path, time: :posix))
  end

  # Codex's image item may carry the image inline, with no saved file.
  defp inline(stdout) do
    stdout
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, event} -> image_items(event)
        {:error, _} -> []
      end
    end)
    |> Enum.flat_map(&Codex.generated_image/1)
    |> Enum.flat_map(&decoded/1)
    |> List.last()
    |> case do
      nil -> {:error, "it finished without saving an image"}
      bytes -> {:ok, bytes}
    end
  end

  defp decoded({:base64, data}) do
    case Base.decode64(data) do
      {:ok, bytes} -> [bytes]
      :error -> []
    end
  end

  defp decoded({:path, _path}), do: []

  defp image_items(%{"type" => type} = item) when type in ~w(image_generation imageGeneration),
    do: [item]

  defp image_items(%{} = map), do: Enum.flat_map(Map.values(map), &image_items/1)
  defp image_items(list) when is_list(list), do: Enum.flat_map(list, &image_items/1)
  defp image_items(_other), do: []

  defp env(harness, home) do
    var = %{codex: "CODEX_HOME", grok: "GROK_HOME"}[harness]

    profile_env =
      harness
      |> Profiles.process_env(home)
      |> Enum.flat_map(fn
        {"CODEX_HOME", value} -> if var, do: [{var, value}], else: []
        pair -> [pair]
      end)

    # Grok has no agent shim to scrub shell-env secrets, so Ontic drops them.
    unset =
      if harness == :grok,
        do: for(name <- Profiles.secret_env_names(), do: {name, false}),
        else: []

    [{"HOME", Ontic.Paths.home()} | profile_env] ++ unset
  end

  defp words(reason) when is_binary(reason), do: reason
  defp words(reason), do: Ontic.Reason.words(reason, "Making an image")

  defp label(harness), do: Ontic.Harness.label(harness)
end
