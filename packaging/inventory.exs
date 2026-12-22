# Include build-only packages too, so a change to runtime selection cannot
# silently drop a dependency or the icons embedded in the compiled CSS.
Mix.start()
[release, destination] = System.argv()
[bw] = Path.wildcard("#{release}/lib/ontic-*/priv/beadwork")
Ontic.Bw.Distribution.verify!(bw)

packages =
  Map.new(Mix.Dep.Lock.read(), fn
    {app, {:hex, _, version, _, _, _, _, _}} ->
      {:ok, terms} = :file.consult(~c"deps/#{app}/hex_metadata.config")
      metadata = Map.new(terms)
      ^version = Map.fetch!(metadata, "version")
      [_ | _] = licenses = Map.fetch!(metadata, "licenses")
      {app, %{version: version, license: Enum.join(licenses, ", ")}}

    {:heroicons, {:git, _, revision, _}} ->
      {:heroicons, %{version: revision, license: "MIT"}}
  end)

[erts, version] = File.read!("#{release}/releases/start_erl.data") |> String.split()
true = File.regular?("#{release}/erts-#{erts}/bin/beam.smp")
otp = File.read!("#{release}/releases/#{version}/OTP_VERSION") |> String.trim()
[app] = Path.wildcard("#{release}/lib/elixir-*/ebin/elixir.app")
{:ok, [{:application, :elixir, info}]} = :file.consult(String.to_charlist(app))

packages =
  packages
  |> Map.put(:bw, %{version: Ontic.Bw.Distribution.revision(), license: "MIT"})
  |> Map.put(:otp, %{version: otp, license: "Apache-2.0"})
  |> Map.put(:erts, %{version: erts, license: "Apache-2.0"})
  |> Map.put(:elixir, %{version: to_string(Keyword.fetch!(info, :vsn)), license: "Apache-2.0"})

File.write!(destination, JSON.encode!(packages))
