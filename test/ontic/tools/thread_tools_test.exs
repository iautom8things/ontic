defmodule Ontic.Tools.ThreadToolsTest do
  # thread.show_file shows the owner files in their thread and answers the agent
  # with counts and per-file error lines, never the text. It stores
  # nothing: the result names each file's real path and the lines shown,
  # which the thread reads again where they lie.
  use Ontic.DataCase, async: true

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.{Agents, Paths, Tools}
  alias Ontic.Agents.HouseLines

  setup :clean_secrets

  setup do
    seeded = seed!()

    repo = Ontic.TestTmp.dir!("show-file-repo")
    File.mkdir_p!(Path.join(repo, ".git"))
    File.mkdir_p!(Path.join(repo, "lib"))

    paths =
      for n <- 1..10 do
        path = Path.join(repo, "lib/f#{n}.ex")
        File.write!(path, Enum.map_join(1..150, "", &"# f#{n} line #{&1}\n"))
        path
      end

    File.write!(Path.join(repo, "lib/short.ex"), Enum.map_join(1..12, "", &"short #{&1}\n"))
    File.write!(Path.join(repo, ".env"), "API_KEY=not-a-real-key\n")

    session = session!(seeded.pm, %{cwd: repo})
    %{repo: repo, paths: paths, ctx: Tools.Context.for_session(session), pm: seeded.pm}
  end

  defp show(ctx, files, extra \\ %{}),
    do: Tools.call(ctx, "thread.show_file", Map.put(extra, "files", files))

  @tag spec: "ontic.tools.show_file"
  test "show_file returns counts, real paths, and per-file errors without repeating file text",
       %{ctx: ctx, paths: [first | _] = paths, repo: repo} do
    files = for path <- paths, do: %{"path" => path, "lines" => "1-100"}
    assert {:ok, result} = show(ctx, files)
    assert result.shown == "Shown to Owner: 10 files, 1,000 lines. Do not repeat their text."
    refute Map.has_key?(result, :errors)
    refute Jason.encode!(result) =~ "line 1"

    assert {:ok, %{files: [short]}} = show(ctx, [%{"path" => "lib/short.ex", "lines" => "1-100"}])
    assert short.lines == "1-12"
    assert {:ok, real} = Ontic.Files.realpath(Path.join(repo, "lib/short.ex"))
    assert short.path == real

    assert {:ok, %{lines: ["short 1" | _], from: 1, to: 12, total: 12}} =
             Tools.Thread.excerpt(short.path, 1, 100)

    assert {:ok, partial} =
             show(ctx, [
               %{"path" => first, "lines" => "1-20"},
               %{"path" => "lib/gone.ex"},
               %{"path" => first, "lines" => "300-400"},
               %{"path" => first, "lines" => "ten to twenty"}
             ])

    assert partial.shown == "Shown to Owner: 1 file, 20 lines. Do not repeat their text."

    assert partial.errors == [
             "lib/gone.ex: no such file.",
             "lib/f1.ex: lines 300-400 start past its end; it has 150 lines.",
             ~s(lib/f1.ex: lines "ten to twenty" is not a range such as 1-100.)
           ]

    assert {:error, message} = show(ctx, [])
    assert message =~ "1 to 20 files"
  end

  @tag spec: "ontic.tools.show_file"
  test "show_file refuses secret paths by name, case, config link, or symlink target",
       %{ctx: ctx, repo: repo} do
    config = Path.join(Paths.config_dir(), "ontic_app.password")
    File.mkdir_p!(Paths.config_dir())
    File.write!(config, "not-a-real-password\n")
    link = Path.join(repo, "notes.txt")
    File.ln_s!(Path.join(repo, ".env"), link)
    File.mkdir_p!(Path.join(repo, ".SSH"))
    File.write!(Path.join(repo, ".SSH/config"), "Host example\n")

    assert {:ok, result} =
             show(ctx, [
               %{"path" => ".env"},
               %{"path" => config},
               %{"path" => "notes.txt"},
               %{"path" => ".SSH/config"}
             ])

    assert result.shown == "Nothing was shown to Owner."
    assert result.files == []
    assert length(result.errors) == 4
    assert Enum.all?(result.errors, &(&1 =~ "it can hold secrets, so Ontic does not show it."))
    refute Jason.encode!(result) =~ "not-a-real"

    for path <-
          ~w(~/.ssh/id_ed25519 ~/.SSH/config /srv/app/.env.production /x/.config/mcpd/token /x/tls/server.pem),
        do: assert(Tools.Thread.secret?(path), path)

    for path <- ~w(/srv/app/.env.example /x/lib/env.ex /x/id_ed25519.pub /x/README.md),
        do: refute(Tools.Thread.secret?(path), path)

    real = Ontic.TestTmp.dir!("config-real")
    cfg_link = Path.join(Ontic.TestTmp.dir!("config-link"), "config")
    File.ln_s!(real, cfg_link)
    File.write!(Path.join(real, "app.password"), "not-a-real-password\n")
    {:ok, real_file} = Ontic.Files.realpath(Path.join(cfg_link, "app.password"))

    env = Ontic.Env.fetch!(Paths)
    Ontic.TestEnv.put(Paths, Keyword.put(env, :config, cfg_link))

    assert {:ok, %{files: [], errors: [_, _] = errs}} =
             show(ctx, [%{"path" => real_file}, %{"path" => Path.join(cfg_link, "app.password")}])

    assert Enum.all?(errs, &(&1 =~ "it can hold secrets"))
  end

  @tag spec: "ontic.tools.show_image"
  @tag spec: "ontic.tools.show_file"
  @tag spec: "ontic.tools.house_lines"
  test "show_image copies images while refusing secrets, and seeded agents hold show_file with house lines",
       %{ctx: ctx, repo: repo} do
    for slug <- ~w(triage-pm chief-of-staff operator helper) do
      version = slug |> Agents.get() |> Agents.current_version()
      assert "thread.show_file" in Enum.map(Tools.granted(version), & &1.name), slug

      assert HouseLines.text(version.tools) =~
               "Prefer `thread_show_file` to show Owner long files or large excerpts; short inline quotes are fine."
    end

    refute HouseLines.text(["ontology.*"]) =~ "thread.show_file"

    bytes =
      Base.decode64!(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCioAAAAASUVORK5CYII="
      )

    File.write!(Path.join(repo, "picture.png"), bytes)

    assert {:ok, result} =
             Tools.call(ctx, "thread_show_image", %{
               "path" => "picture.png",
               "caption" => "One pixel"
             })

    assert result.caption == "One pixel"
    assert result.shown =~ "Do not describe"
    assert OnticWeb.PageLinks.href(result.link) == "/files/a/" <> result.image.id
    assert {:ok, ^bytes, "image/png"} = Ontic.Attachments.read(result.image.id, true)
    File.write!(Path.join(repo, "large.png"), bytes <> :binary.copy(<<0>>, 8_000_000))
    assert {:error, error} = Tools.call(ctx, "thread_show_image", %{"path" => "large.png"})
    assert error =~ "over 8 MB"
    assert {:error, error} = Tools.call(ctx, "thread_show_image", %{"path" => ".env"})
    assert error =~ "can hold secrets"
    File.ln_s!(Path.join(repo, ".env"), Path.join(repo, "secret-link.png"))
    assert {:error, error} = Tools.call(ctx, "thread_show_image", %{"path" => "secret-link.png"})
    assert error =~ "can hold secrets"
  end

  @tag spec: "ontic.tools.show_image"
  test "a work session shows no personal picture through a link, but its own project's and thread's",
       %{repo: repo, pm: pm} do
    alias Ontic.{Attachments, Projects}

    home = Ontic.TestTmp.dir!("show-image-home")
    own = Path.join(home, "garden")
    File.mkdir_p!(own)
    png = Path.expand("../../../priv/static/images/logo.svg", __DIR__) |> File.read!()
    for dir <- [home, own], do: File.write!(Path.join(dir, "plan.svg"), png)

    # The folder of one personal project lies in that of another.
    {:ok, _} = Projects.create(:owner, %{name: "Home", domain: :personal, workdir: home})

    {:ok, garden} =
      Projects.create(:owner, %{name: "Garden", domain: :personal, workdir: own})

    {:ok, kept} = Attachments.put({:personal, Ecto.UUID.generate()}, png, "kept.svg")

    links =
      for {name, target} <- [{"a.svg", kept.path}, {"b.svg", Path.join(home, "plan.svg")}] do
        link = Path.join(repo, name)
        File.ln_s!(target, link)
        link
      end

    login = %{profile: "work", domain: :work, cwd: repo}
    work = session!(pm, login)
    mine = session!(pm, Map.put(login, :project_id, garden.id))
    image = &Tools.call(Tools.Context.for_session(&1), "thread.show_image", %{"path" => &2})

    for session <- [work, mine], path <- [kept.path | links] do
      assert {:error, why} = image.(session, path)
      assert why =~ "it is personal"
    end

    plan = Path.join(own, "plan.svg")
    assert {:error, _personal} = image.(work, plan)
    assert {:ok, %{image: %{name: "plan.svg"}}} = image.(mine, plan)

    {:ok, came} = Attachments.put(Attachments.scope(mine), png, "came.svg")
    assert {:ok, _shown} = image.(mine, came.path)
  end

  @tag spec: "ontic.tools.show_file"
  test "in a repo project's session a relative path falls back to checkout while refusing secrets and personal repos",
       %{repo: repo, pm: pm} do
    u = System.unique_integer([:positive])
    elsewhere = Ontic.TestTmp.dir!("show-file-state")

    repo_ctx = fn domain ->
      {:ok, project} =
        Ontic.Projects.create(:owner, %{
          name: "Checkout #{domain} #{u}",
          domain: domain,
          workdir: repo,
          repo_key: "octocat/checkout-#{domain}-#{u}"
        })

      Tools.Context.for_session(session!(pm, %{cwd: elsewhere, project_id: project.id}))
    end

    work = repo_ctx.(:work)
    assert {:ok, %{files: [short]}} = show(work, [%{"path" => "lib/short.ex"}])
    assert {:ok, real} = Ontic.Files.realpath(Path.join(repo, "lib/short.ex"))
    assert short.path == real

    assert {:ok, %{errors: [secret]}} = show(work, [%{"path" => ".env"}])
    assert secret =~ "it can hold secrets"

    personal = repo_ctx.(:personal)
    assert {:ok, %{errors: [missing]}} = show(personal, [%{"path" => "lib/short.ex"}])
    assert missing =~ "no such file"
  end
end
