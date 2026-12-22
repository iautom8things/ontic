defmodule Mix.Tasks.Ontic.Scan.Fixtures do
  use Mix.Task

  @shortdoc "Scan fixtures offline and report only file, line and rule"
  @requirements ["compile"]

  # Literal stand-ins in recorded MCP and provider protocol fixtures.
  @placeholders [
    "Bearer {bearer}",
    "Bearer not-the-bearer-from-ontic-key",
    "Bearer ONTIC_MCP_TOKEN_PLACEHOLDER"
  ]

  @impl Mix.Task
  def run([]), do: run(["test/fixtures"])

  def run([dir]) do
    unless match?({:ok, %{type: :directory}}, File.lstat(dir)),
      do: Mix.raise("Missing fixture directory")

    scan(dir)
    Mix.shell().info("Fixtures clean")
  end

  defp scan(path) do
    case File.lstat!(path).type do
      :directory -> Enum.each(Enum.sort(File.ls!(path)), &scan(Path.join(path, &1)))
      :regular -> check(path, File.read!(path))
      _ -> :ok
    end
  end

  defp placeholder?(chars, hit) do
    value = List.to_string(Enum.slice(chars, hit.start, hit.length))
    prefix = ~s("ONTIC_MCP_)

    value in @placeholders or
      (value == ~s(TOKEN":"set") and hit.start >= byte_size(prefix) and
         Enum.slice(chars, hit.start - byte_size(prefix), byte_size(prefix)) ==
           String.to_charlist(prefix))
  end

  defp check(path, text) do
    case Ontic.Secrets.Builtin.screen(text, []) do
      :clean ->
        :ok

      {:error, _} ->
        Mix.raise("#{path}: screening failed")

      {:found, hits} ->
        chars = String.to_charlist(text)

        for hit <- hits,
            not placeholder?(chars, hit) do
          line = 1 + Enum.count(Enum.take(chars, hit.start), &(&1 == ?\n))
          Mix.raise("#{path}:#{line}  #{hit.kind} [redacted]")
        end
    end
  end
end
