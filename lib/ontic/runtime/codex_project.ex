defmodule Ontic.Runtime.CodexProject do
  @moduledoc """
  The settings a project brings for Codex, in .codex/config.toml of the session's folder
  or one above it in the repository (ontic.harness.codex.project_settings).

  Codex trusts a folder by itself once a session ran there. Its settings then lie over
  the owner's, key by key. A flag of Ontic's wins only for the keys it names, so a header
  or a tool list of the project's would stay on a server Ontic mounts, or on Ontic's own.
  """
  alias Ontic.Ops.Disk

  @most 1_000_000

  @doc """
  The flags that keep the project's settings out when they say something about one of the
  servers `names`, and the line for the thread. `home` is the owner's own Codex folder.
  Codex has no way to drop single keys, so all of the project's settings go, and Codex
  then reads no AGENTS.md of the project's either.
  """
  @spec guard(Path.t(), Path.t() | nil, [String.t()]) :: {[String.t()], String.t() | nil}
  def guard(cwd, home, names) do
    found = cwd |> files(home) |> Enum.map(&names_in(&1, names))

    cond do
      names = Enum.find(found, &match?([_ | _], &1)) ->
        out(
          cwd,
          "The project's Codex settings change #{Enum.join(names, ", ")}, which only Ontic may set."
        )

      :unsure in found ->
        out(cwd, "Ontic could not read which servers the project's Codex settings change.")

      true ->
        {[], nil}
    end
  end

  defp out(cwd, why) do
    {trust(folders(cwd), "untrusted"),
     why <> " So its Codex settings and its AGENTS.md are off in this session."}
  end

  # Codex looks from the folder up to the repository's top, or in the folder alone.
  defp files(cwd, home) do
    up = cwd |> Path.expand() |> up()
    top = Enum.find_index(up, &File.exists?(Path.join(&1, ".git"))) || 0

    for folder <- Enum.take(up, top + 1),
        codex = Path.join(folder, ".codex"),
        codex != home,
        do: Path.join(codex, "config.toml")
  end

  defp names_in(path, names) do
    case Disk.read_bounded(path, @most, timeout: 2_000) do
      {:ok, text} -> named(text, names)
      {:error, reason} when reason in [:enoent, :enotdir] -> []
      {:error, _unreadable} -> :unsure
    end
  end

  # A quoted key can spell its letters as numbers.
  defp named(text, names) do
    servers? = String.contains?(text, "mcp_servers")
    found = if servers?, do: Enum.filter(names, &key?(text, &1)), else: []

    cond do
      found != [] -> found
      servers? and text =~ ~r/\\[uUxX]/ -> :unsure
      text =~ ~r/^[^#=\n]*"[^"\n]*\\[uUxX]/m -> :unsure
      true -> []
    end
  end

  defp key?(text, name),
    do: text =~ ~r/(?<![A-Za-z0-9_-])#{Regex.escape(name)}["']?[ \t]*[.\]=]/

  @doc "The folder and each one above it, as it was named and with every link resolved."
  @spec folders(Path.t()) :: [Path.t()]
  def folders(cwd) do
    path = Path.expand(cwd)

    real =
      case Disk.realpath(path) do
        {:ok, real} -> real
        _missing -> path
      end

    Enum.uniq(up(path) ++ up(real))
  end

  defp up("/"), do: ["/"]
  defp up(path), do: [path | path |> Path.dirname() |> up()]

  @doc "The flag that sets how far Codex trusts `folders`, whatever its own settings say."
  # Codex takes the nearest folder's own word before the repository's.
  @spec trust([Path.t()], String.t()) :: [String.t()]
  def trust(folders, level) do
    entries = Enum.map_join(folders, ",", &~s(#{Jason.encode!(&1)}={trust_level="#{level}"}))
    ["-c", "projects={#{entries}}"]
  end
end
