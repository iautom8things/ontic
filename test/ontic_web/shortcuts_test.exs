defmodule OnticWeb.ShortcutsTest do
  # The registry of keyboard shortcuts and what the owner saved over it.
  use Ontic.DataCase, async: true

  @moduletag :web_pages

  alias Ontic.Settings
  alias Ontic.Settings.{Resolve, Revision, Schema}
  alias OnticWeb.Shortcuts

  defp save(values) do
    head = Settings.current(:workspace)

    assert {:ok, _} =
             Settings.put(:owner, :workspace, "shortcuts", values, (head && head.version) || 0)
  end

  defp saved, do: Resolve.committed()["shortcuts"].value

  @tag spec: "ontic.web.shell.req.shortcut_registry"
  test "no two actions share a default, and each default could be saved" do
    actions = Shortcuts.actions()
    keys = Enum.map(actions, & &1.key)
    assert keys == Enum.uniq(keys)
    assert Enum.uniq_by(actions, & &1.id) == actions
    assert Shortcuts.key("annotate") == "mod+shift+s"
    assert Shortcuts.key("shortcuts") == "mod+?"
    assert Shortcuts.key("go_workers") == "g w"

    # A default of one that another one could not take would leave no way back.
    for %{key: key} <- actions, String.starts_with?(key, "mod+") do
      refute match?({:refused, _}, Shortcuts.change("pin", key))
    end
  end

  @tag spec: "ontic.web.shell.req.shortcut_registry"
  test "a change is saved as what differs, and reset takes it back" do
    assert :ok = Shortcuts.change("annotate", "mod+j")
    assert saved() == %{"annotate" => "mod+j"}
    assert Shortcuts.key("annotate") == "mod+j"
    assert %{key: "mod+j", mac: "⌘ J", pc: "Ctrl+J"} = Shortcuts.bindings()["annotate"]

    assert :ok = Shortcuts.change("go_workers", "g x")
    assert :ok = Shortcuts.reset("annotate")
    assert saved() == %{"go_workers" => "g x"}
    assert :ok = Shortcuts.reset_all()
    assert saved() == %{}
    assert {:error, :unknown_action} = Shortcuts.change("nothing", "x")
  end

  @tag spec: "ontic.web.shell.req.shortcut_registry"
  test "a key of another action is named, swapped on request, and reset asks the same" do
    assert {:taken, %{id: "diff"}, true} = Shortcuts.change("annotate", "mod+shift+d")
    assert saved() == %{}

    assert :ok = Shortcuts.change("annotate", "mod+shift+d", true)
    assert %{"annotate" => "mod+shift+d", "diff" => "mod+shift+s"} = Shortcuts.keys()

    assert {:taken, %{id: "diff"}, true} = Shortcuts.reset("annotate")
    assert :ok = Shortcuts.reset("annotate", true)
    assert saved() == %{}

    # Annotate page works while they type, so it never takes p in return.
    assert {:taken, %{id: "annotate"}, false} = Shortcuts.change("pin", "mod+shift+s")
    assert {:taken, %{id: "annotate"}, false} = Shortcuts.change("pin", "mod+shift+s", true)
    assert saved() == %{}
  end

  @tag spec: "ontic.web.shell.req.shortcut_registry"
  test "it refuses what the system, the browser, the menu and Ontic keep" do
    for key <- ~w(mod+q mod+w mod+c mod+v mod+x mod+a mod+z mod+r mod+h mod+m mod+shift+z mod+0
                  mod+1 mod+9 mod+[ escape enter tab mod+enter mod+escape f5 space alt+x
                  arrowdown mod+arrowleft g ] control) ++ ["g 1", "x y", "g g g", "mod++", ""] do
      assert {:refused, why} = Shortcuts.change("tickets", key)
      assert why != ""
    end

    assert {:refused, why} = Shortcuts.change("annotate", "x")
    assert why =~ "types in a text field"
    assert saved() == %{}
  end

  @tag spec: "ontic.web.shell.req.shortcut_registry"
  test "a saved key that is bad, unknown or shared falls back to the default" do
    save(%{
      "annotate" => "mod+q",
      "tickets" => 7,
      "pin" => "x",
      "diff" => "mod+u",
      "inspector" => "mod+u",
      "from_a_newer_release" => "mod+shift+u"
    })

    keys = Shortcuts.keys()
    assert %{"annotate" => "mod+shift+s", "tickets" => "mod+b", "pin" => "x"} = keys
    assert %{"diff" => "mod+shift+d", "inspector" => "mod+shift+i"} = keys
    assert keys |> Map.values() |> Enum.uniq() |> length() == map_size(keys)

    # Another change keeps what only a newer release knows.
    assert :ok = Shortcuts.change("annotate", "mod+j")
    assert %{"from_a_newer_release" => "mod+shift+u", "annotate" => "mod+j"} = saved()
    assert Shortcuts.in_force("nonsense") == Shortcuts.in_force(%{})
  end

  @tag spec: "ontic.platform.versioned_settings"
  test "they lie where an older release carries them through and never checks them" do
    assert :ok = Shortcuts.change("annotate", "mod+j")
    row = Repo.get_by!(Revision, scope: "workspace", version: 1)
    assert row.values == %{"private" => %{"limits" => %{"shortcuts" => %{"annotate" => "mod+j"}}}}
    assert Schema.valid?("workspace", "shortcuts", %{"annotate" => ["any", "shape"]})
    assert {:ok, _} = Settings.put(:owner, :workspace, "worker_cap", 7, 1)
    assert Shortcuts.key("annotate") == "mod+j"
  end

  @tag spec: "ontic.web.shell.req.shortcut_registry"
  test "keys read as each keyboard names them" do
    for {key, mac, pc} <- [
          {"mod+shift+s", "⌘ ⇧ S", "Ctrl+Shift+S"},
          {"mod+?", "⌘ ?", "Ctrl+?"},
          {"mod+alt+arrowdown", "⌘ ⌥ ↓", "Ctrl+Alt+↓"},
          {"g h", "g h", "g h"},
          {"g shift+d", "g D", "g D"},
          {"j", "j", "j"},
          {"mod", "⌘", "Ctrl"},
          {"escape", "Esc", "Esc"}
        ] do
      assert Shortcuts.words(key, :mac) == mac
      assert Shortcuts.words(key, :pc) == pc
    end
  end
end
