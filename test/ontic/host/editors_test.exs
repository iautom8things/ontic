defmodule Ontic.Host.EditorsTest do
  use ExUnit.Case, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.git_diff.on_demand"

  alias Ontic.Host.Editors

  setup do: Ontic.TestEnv.mark_async()

  test "detects installed editors via injected probes and preserves priority order" do
    installed_bins = MapSet.new(["zed", "code"])
    installed_apps = MapSet.new(["Ghostty", "Finder"])

    opts = [
      os_type: {:unix, :darwin},
      find_executable: fn bin ->
        if MapSet.member?(installed_bins, bin), do: "/usr/local/bin/#{bin}"
      end,
      app_exists?: fn app -> MapSet.member?(installed_apps, app) end
    ]

    ids = opts |> Editors.available() |> Enum.map(& &1.id)
    assert ids == ["zed", "code", "ghostty", "finder"]
  end

  test "validate_path allows existing local paths and rejects relative or missing ones" do
    tmp = Ontic.TestTmp.dir!("editors-path")
    file = Path.join(tmp, "demo.ex")
    File.write!(file, "defmodule Demo, do: :ok\n")

    assert {:ok, expanded} = Editors.validate_path(file)
    assert expanded == Path.expand(file)
    assert {:ok, ^tmp} = Editors.validate_path(tmp)

    assert {:error, :invalid_path} = Editors.validate_path("relative/path.ex")
    assert {:error, :invalid_path} = Editors.validate_path("")
    assert {:error, :not_found} = Editors.validate_path(Path.join(tmp, "missing.ex"))

    ssh_dir = Path.join(tmp, ".ssh")
    File.mkdir_p!(ssh_dir)
    assert {:ok, ^ssh_dir} = Editors.validate_path(ssh_dir)

    aws_file = Path.join([tmp, ".aws", "credentials"])
    File.mkdir_p!(Path.dirname(aws_file))
    File.write!(aws_file, "secret")
    assert {:ok, ^aws_file} = Editors.validate_path(aws_file)
  end

  test "command_for builds safe argv with optional line number for CLI editors and macOS apps" do
    tmp = Ontic.TestTmp.dir!("editors-cmd")
    file = Path.join(tmp, "a.ex")
    File.write!(file, "ok\n")

    assert {:ok, {"/usr/local/bin/zed", [arg]}} =
             Editors.command_for(
               %{id: "zed", kind: :editor, cli_path: "/usr/local/bin/zed", app: "Zed"},
               file,
               42
             )

    assert arg == "#{file}:42"

    assert {:ok, {"/usr/local/bin/cursor", ["-g", arg2]}} =
             Editors.command_for(
               %{id: "cursor", kind: :editor, cli_path: "/usr/local/bin/cursor", app: "Cursor"},
               file,
               12
             )

    assert arg2 == "#{file}:12"

    assert {:ok, {"/usr/local/bin/code", ["-g", arg3]}} =
             Editors.command_for(
               %{
                 id: "code",
                 kind: :editor,
                 cli_path: "/usr/local/bin/code",
                 app: "Visual Studio Code"
               },
               file,
               7
             )

    assert arg3 == "#{file}:7"

    assert {:ok, {"open", ["-a", "Ghostty", ^tmp]}} =
             Editors.command_for(%{id: "ghostty", kind: :terminal, app: "Ghostty"}, tmp, nil)

    assert {:ok, {"open", ["-R", ^file]}} =
             Editors.command_for(%{id: "finder", kind: :finder, app: "Finder"}, file, nil)
  end

  test "open validates path and delegates to injected runner without forking real apps" do
    tmp = Ontic.TestTmp.dir!("editors-open")
    file = Path.join(tmp, "hello.ex")
    File.write!(file, "ok")
    parent = self()

    Ontic.TestEnv.put(Editors,
      os_type: {:unix, :darwin},
      find_executable: fn
        "zed" -> "/usr/local/bin/zed"
        _ -> nil
      end,
      app_exists?: fn
        "Finder" -> true
        _ -> false
      end,
      runner: fn exe, args ->
        send(parent, {:opened, exe, args})
        :ok
      end
    )

    assert {:ok, %{id: "zed"}} = Editors.open(file, editor: "zed", line: 5)
    assert_received {:opened, "/usr/local/bin/zed", [arg]}
    assert arg == "#{Path.expand(file)}:5"

    assert {:error, :editor_unavailable} = Editors.open(file, editor: "cursor")
    assert {:error, :not_found} = Editors.open(Path.join(tmp, "nope.ex"), editor: "zed")
  end
end
