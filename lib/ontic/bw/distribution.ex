defmodule Ontic.Bw.Distribution do
  @moduledoc "Build Beadwork on the release host. Starter installations need neither Go nor a PATH entry."
  @revision "5d4527e713dffbacc88f6df3c13256b88f948806"
  @notice "04309cfdcb04122a3db999df5f89ed4c1023b77afcf095b78aac9bfe434a764f"

  def revision, do: @revision

  def package(release) do
    version = release.applications.ontic[:vsn]
    build!(Path.join([release.path, "lib", "ontic-#{version}", "priv", "beadwork"]))
    release
  end

  def build!(destination) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "beadwork-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    File.mkdir!(dir)

    try do
      run!(dir, "git", ~w(init -q))

      source =
        case System.get_env("ONTIC_BEADWORK_MIRROR") do
          empty when empty in [nil, ""] -> "https://github.com/jallum/beadwork.git"
          "https://" <> _ = url -> url
          mirror -> Path.expand(mirror)
        end

      run!(dir, "git", ["fetch", "--depth=1", source, @revision])

      run!(dir, "git", ["checkout", "--detach", @revision])
      verify!(dir)
      # Without it, bw sync drops a ticket that another process writes at the same moment.
      run!(dir, "git", ["apply", Path.expand("packaging/beadwork-sync.patch")])
      File.mkdir_p!(destination)
      run!(dir, "go", ~w(build -mod=readonly -trimpath -buildvcs=false -o bw ./cmd/bw))

      run!(dir, Path.join(dir, "bw"), ["--help"])

      for name <- ["LICENSE", "bw"],
          do: File.cp!(Path.join(dir, name), Path.join(destination, name))

      File.chmod!(Path.join(destination, "bw"), 0o755)
    after
      File.rm_rf!(dir)
    end
  end

  def verify!(dir) do
    notice = File.read!(Path.join(dir, "LICENSE"))

    unless Base.encode16(:crypto.hash(:sha256, notice), case: :lower) == @notice,
      do: raise("Beadwork license differs from the pinned MIT notice")

    :ok
  end

  defp run!(dir, cmd, args) do
    clean_git =
      for {"GIT_" <> _ = key, _} <- System.get_env(), key != "GIT_TERMINAL_PROMPT", do: {key, nil}

    env = [
      {"GIT_TERMINAL_PROMPT", "0"},
      {"CGO_ENABLED", "0"},
      {"GOTOOLCHAIN", "go1.26.12"},
      {"GOWORK", "off"},
      {"GOFLAGS", ""} | clean_git
    ]

    case System.cmd(cmd, args, cd: dir, env: env, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {reason, _} -> raise "Beadwork build failed: #{reason}"
    end
  end

  def executable(name, env) do
    if Ontic.Instances.starter?() do
      if name == "bw" do
        dir =
          Ontic.Env.get(__MODULE__, [])[:bundle_dir] ||
            Application.app_dir(:ontic, "priv/beadwork")

        file = Path.join(dir, "bw")
        if File.regular?(file) && System.find_executable(file), do: file, else: :missing_bundle
      end
    else
      case List.keyfind(env, "PATH", 0) do
        {"PATH", path} -> find(name, path)
        nil -> legacy()[name]
      end
    end
  end

  def provisioner(env) do
    executable("bw-stock", env) || executable("bw", env)
  end

  defp legacy do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        paths = Map.new(~w(bw bw-stock bw-url), &{&1, System.find_executable(&1)})
        :persistent_term.put(__MODULE__, paths)
        paths

      paths ->
        paths
    end
  end

  defp find(name, path) do
    case :os.find_executable(String.to_charlist(name), String.to_charlist(path)) do
      false -> nil
      exe -> List.to_string(exe)
    end
  end
end
