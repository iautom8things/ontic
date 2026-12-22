defmodule Mix.Tasks.Ontic.Tailwind.Sign do
  @shortdoc "Signs Tailwind's macOS binary so macOS lets it run"
  @moduledoc """
  Tailwind's standalone macOS binary ships with a signature that no longer
  matches it, and macOS kills it on launch (exit 137). This task gives the
  binary an ad hoc signature when `codesign -v` rejects it. Without
  codesign, as on Linux, or when the binary is missing or already verifies, it
  does nothing.

      mix ontic.tailwind.sign [PATH]

  PATH defaults to the binary `mix tailwind.install` writes. `mix
  assets.setup` runs this task after `tailwind.install`, and `mix
  assets.build` and `mix assets.deploy` (bin/ontic-ship's build) start
  with `assets.setup`. The dev watcher runs `install_and_run/2`.
  """
  use Mix.Task

  @impl Mix.Task
  def run([]), do: sign(Tailwind.bin_path())
  def run([path]), do: sign(path)

  @doc """
  `Tailwind.install_and_run/2` with the binary signed before it runs, for the
  dev endpoint's watcher.
  """
  @spec install_and_run(atom(), [String.t()]) :: non_neg_integer()
  def install_and_run(profile, args) do
    unless File.exists?(Tailwind.bin_path()), do: Tailwind.install()
    sign(Tailwind.bin_path())
    Tailwind.run(profile, args)
  end

  defp sign(path) do
    with codesign when is_binary(codesign) <- System.find_executable("codesign"),
         true <- File.regular?(path),
         {_output, status} when status != 0 <-
           System.cmd(codesign, ["-v", path], stderr_to_stdout: true) do
      case System.cmd(codesign, ["--force", "--sign", "-", path], stderr_to_stdout: true) do
        {_output, 0} ->
          Mix.shell().info("ontic.tailwind.sign: signed #{path} ad hoc")

        {output, _status} ->
          Mix.raise("ontic.tailwind.sign: codesign could not sign #{path}:\n#{output}")
      end
    end

    :ok
  end
end
