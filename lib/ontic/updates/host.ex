defmodule Ontic.Updates.Host do
  @moduledoc "Local build metadata, bounded discovery and handoff to the host's supervisor."
  alias Ontic.Ops.{Cmd, Health, Quiet, ShipReceipt}
  alias Ontic.Updates.Starter

  def enabled?, do: System.get_env("RELEASE_ROOT") != nil
  def quiet, do: Quiet.report()

  def current do
    release = Health.release([])
    sha = if release["sha"] == "dev", do: dev_sha(), else: release["full_sha"] || release["sha"]

    built_at =
      case DateTime.from_iso8601(release["built_at"] || "") do
        {:ok, time, _} -> time
        _ -> nil
      end

    %{
      version: to_string(Application.spec(:ontic, :vsn)),
      sha: String.slice(sha || "unknown", 0, 8),
      full_sha: sha,
      built_at: built_at,
      mode:
        if(release["mode"] == "starter" or not is_nil(Starter.root()),
          do: :starter,
          else: :source
        )
    }
  end

  if Mix.env() == :dev do
    defp dev_sha do
      case Cmd.run_leaf("git", ["rev-parse", "HEAD"], timeout: 1000) do
        {:ok, {sha, 0}} -> String.trim(sha)
        _ -> "dev"
      end
    end
  else
    defp dev_sha, do: "dev"
  end

  defp checkout,
    do: System.get_env("ONTIC_UPDATE_CHECKOUT") || Health.release([])["checkout"] || File.cwd!()

  def check(%{mode: :starter}), do: Starter.check()

  def check(%{mode: :source, full_sha: running}) do
    with :ok <- prerequisites(),
         true <- valid_sha?(running),
         {:ok, _} <-
           git([
             "fetch",
             "--no-tags",
             "--no-write-fetch-head",
             "origin",
             "refs/heads/main:refs/remotes/origin/main"
           ]),
         {:ok, main} <- git(["rev-parse", "origin/main"]),
         {:ok, _} <- git(["merge-base", "--is-ancestor", "HEAD", main]),
         {:ok, _} <- git(["merge-base", "--is-ancestor", running, main]) do
      if running != main do
        with {:ok, subjects} <-
               git(["log", "--no-merges", "--format=%s", running <> ".." <> main]) do
          %{
            id: main,
            label: String.slice(main, 0, 8),
            notes: String.split(subjects, "\n", trim: true)
          }
        end
      end
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :source}
    end
  end

  defp valid_sha?(sha), do: is_binary(sha) and Regex.match?(~r/\A[0-9a-f]{40}\z/, sha)

  @doc false
  def prerequisites(dir \\ checkout(), home \\ Ontic.Paths.home()) do
    controller = Path.join(home, ".local/lib/ontic-deploy/current")

    cond do
      not File.regular?(Path.join(controller, "ui-update-v1")) ->
        {:error, :controller}

      not File.regular?(Path.join(controller, "deploy-hold-v1")) ->
        {:error, :controller}

      not File.regular?(Path.join(controller, "overlay-v1")) ->
        {:error, :controller}

      overlay?(dir) and not File.regular?(Path.join(controller, "overlay-v2")) ->
        {:error, :controller}

      git(["symbolic-ref", "--short", "-q", "HEAD"], dir) != {:ok, "main"} ->
        {:error, :branch}

      git(["status", "--porcelain", "--untracked-files=no"], dir) != {:ok, ""} ->
        {:error, :dirty}

      true ->
        :ok
    end
  end

  # A public checkout names the overlay that holds this host's private files.
  defp overlay?(dir),
    do: match?({:ok, path} when path != "", git(["config", "--get", "ontic.overlay"], dir))

  defp git(args, dir \\ checkout()) do
    with {:ok, {{out, _}, 0}} <-
           Cmd.run_group(System.find_executable("git"), args,
             cd: dir,
             env: [{"GIT_TERMINAL_PROMPT", "0"}],
             timeout: to_timeout(second: 15),
             separate_stderr?: true
           ) do
      {:ok, String.trim(out)}
    else
      _ -> {:error, :source}
    end
  end

  @doc false
  def build_env(vars) do
    [
      :clear,
      {"HOME", Ontic.Paths.home()},
      {"PATH",
       "/opt/homebrew/bin:/usr/bin:#{Ontic.Paths.home()}/.asdf/shims:" <>
         System.fetch_env!("PATH")}
    ] ++ Map.to_list(Map.take(vars, ~w(GOPATH GOMODCACHE GOCACHE)))
  end

  def start(%{mode: :source, full_sha: running}, %{id: sha}) do
    id = Ecto.UUID.generate()
    dir = checkout()

    with :ok <- prerequisites(dir),
         true <- enabled?() and valid_sha?(sha),
         {:ok, {_, 0}} <-
           Cmd.run_group(Path.join(dir, "bin/ontic-ship"), ["--update", sha, id],
             cd: dir,
             env: build_env(System.get_env()),
             timeout: to_timeout(second: 35)
           ) do
      {:ok, {:source, id, running}}
    else
      {:error, reason} when reason in [:controller, :branch, :dirty] -> {:error, reason}
      _ -> {:error, :handoff}
    end
  end

  def start(%{mode: :starter}, target), do: Starter.start(target)
  def recover(%{mode: :starter}), do: Starter.recover()

  def recover(%{mode: :source, full_sha: sha}) do
    with {:ok, id} <- File.read(Path.join(ShipReceipt.ship_dir(), "ui-update")),
         {:ok, attempt} <- ShipReceipt.load_attempt(id),
         true <- recoverable?(attempt, sha) do
      {:source, id, sha}
    else
      _ -> nil
    end
  end

  defp recoverable?(attempt, sha) do
    valid_sha?(sha) and
      (attempt.target_sha == sha or
         (is_binary(attempt.prev_sha) and byte_size(attempt.prev_sha) >= 7 and
            String.starts_with?(sha, attempt.prev_sha) and
            (attempt.phase != "finished" or attempt.outcome != "verified")))
  end

  def progress({:starter, digest}), do: Starter.progress(digest)

  # The current symlink can move while this VM is still serving.
  def progress({:source, id, running}) do
    case ShipReceipt.load_attempt(id) do
      {:ok, attempt} -> phase(attempt, running)
      _ -> {:error, :receipt}
    end
  end

  defp phase(%{phase: "finished", outcome: "verified", code: 0, target_sha: sha}, sha) do
    if valid_sha?(sha), do: :updated, else: {:error, :receipt}
  end

  defp phase(%{phase: "finished", outcome: "rolled_back"}, _sha), do: {:error, :rolled_back}
  defp phase(%{phase: "restarting"}, _sha), do: :restarting
  defp phase(%{phase: "verifying"}, _sha), do: :verifying
  defp phase(%{phase: "rolling_back"}, _sha), do: :rolling_back
  defp phase(%{phase: phase}, _sha) when phase in ~w(prepared accepted migrating), do: :building
  defp phase(_, _), do: {:error, :deploy}
end
