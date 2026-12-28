defmodule Mix.Tasks.Ontic.Tailwind.Fetch do
  @shortdoc "Downloads Tailwind's binary and checks its SHA-256"
  @moduledoc """
  Writes the Tailwind binary of the configured version to where `mix tailwind`
  runs it from, unless a file is there. `mix tailwind.install` refuses a server
  with more than two certificates between its own and the root, and GitHub sends
  three.

  The server's certificate is checked, and the file must have the SHA-256 that
  GitHub names for it in the release. A new version in config/config.exs needs
  its digests here:

      gh api repos/tailwindlabs/tailwindcss/releases/tags/vVERSION \\
        --jq '.assets[] | "\\(.name) \\(.digest)"'
  """
  use Mix.Task

  @version "4.1.12"
  @sha256 %{
    "linux-arm64" => "181332974fff1b3423ad75d6a2f1d09adf1ca63eb1324db0afbc4c30ff1ad086",
    "linux-arm64-musl" => "eaedd516e9885a02ca752833b8acbf378c463b89abc1bf00f307fe4f523e1e7f",
    "linux-x64" => "5eeee66ea237eae9a160fa3314fd0cf76ab993551a99fafb16fa1db6c6b90289",
    "linux-x64-musl" => "a8a1926a2951a5da0684c568d612bc0a590600334d3a85d0e63ea90ac7ced2e5",
    "macos-arm64" => "7d69be1776bbe8a49e15714d9873d08959c320aff0f0714d8d8e6d9d00d9b543",
    "macos-x64" => "fc935d51813442472c2e1b28582fec3df204379e53d5724937d516dd425af37c",
    "windows-x64.exe" => "27e14fd9c0872281464da9c0991709e0f7cadedc60e4acfac371299246d54669"
  }

  @impl Mix.Task
  def run(_args), do: fetch(Tailwind.bin_path())

  @doc "Downloads the binary to `path` unless a file is there. `opts` go to Req."
  @spec fetch(Path.t(), keyword()) :: :ok
  def fetch(path, opts \\ []) do
    if File.exists?(path), do: :ok, else: download(path, opts)
  end

  defp download(path, opts) do
    target = target(path)
    sha256 = @sha256[target] || Mix.raise("ontic.tailwind.fetch: no SHA-256 for #{target}")

    url =
      "https://github.com/tailwindlabs/tailwindcss/releases/download/v#{@version}/tailwindcss-#{target}"

    {:ok, _} = Application.ensure_all_started(:req)
    Mix.shell().info("ontic.tailwind.fetch: downloading #{url}")

    body =
      case Req.get(url, [raw: true, connect_options: [transport_opts: [depth: 10]]] ++ opts) do
        {:ok, %{status: 200, body: body}} ->
          body

        {:ok, %{status: status}} ->
          Mix.raise("ontic.tailwind.fetch: GitHub answered #{status} for #{url}")

        {:error, error} ->
          Mix.raise("""
          ontic.tailwind.fetch: could not download #{url}: #{Exception.message(error)}
          You can put the file at #{path} yourself and make it executable.
          """)
      end

    if Base.encode16(:crypto.hash(:sha256, body), case: :lower) != sha256,
      do: Mix.raise("ontic.tailwind.fetch: #{url} does not have the expected SHA-256")

    # A download cut short never stands at the path.
    part = path <> ".part"
    File.mkdir_p!(Path.dirname(path))
    File.write!(part, body)
    File.chmod!(part, 0o755)
    File.rename!(part, path)
  end

  # Tailwind.bin_path/0 ends in tailwind-TARGET-VERSION.
  defp target(path) do
    with "tailwind-" <> name <- Path.basename(path),
         true <- String.ends_with?(name, "-" <> @version) do
      String.replace_suffix(name, "-" <> @version, "")
    else
      _other ->
        Mix.raise(
          "ontic.tailwind.fetch: #{path} is not Tailwind #{@version}. " <>
            "A new version needs its SHA-256 in this task."
        )
    end
  end
end
