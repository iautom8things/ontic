defmodule OnticWeb.Shortcuts do
  @moduledoc """
  The one registry of keyboard shortcuts (ontic.web.shell.req.shortcut_registry): what each
  does, its default key and the key it has now. The key handler (.Keys), the frames of widgets,
  the shortcuts sheet, the settings page, the hints and the menu of Ontic.app all read it.
  The places to go to come from OnticWeb.Nav with their chords.

  A key is written as assets/js reads it from a press (priv/parts/keys.js): "mod+shift+s", "j",
  "?" or "g h" for one key after another. mod is Cmd on a Mac and Ctrl elsewhere. A sign names
  the character it types, so Cmd+Shift+/ is "mod+?".

  The owner's changes are the setting "shortcuts", a map of action ids to keys that holds only
  what differs from the defaults. A saved key that no longer fits, or that two actions share,
  falls back to its default, and an id nobody knows is kept and ignored.
  """

  alias Ontic.Settings
  alias OnticWeb.Nav

  @type action :: %{
          required(:id) => String.t(),
          required(:label) => String.t(),
          required(:key) => String.t(),
          optional(:always) => boolean(),
          optional(:note) => String.t()
        }

  # always: it must work while they type, so its key needs mod.
  @anywhere [
    %{id: "annotate", label: "Annotate page", key: "mod+shift+s", always: true},
    %{id: "shortcuts", label: "Show or hide the shortcuts", key: "mod+?", always: true},
    %{id: "search", label: "Search Ontic", key: "mod+k", always: true},
    %{id: "tickets", label: "Open tickets", key: "mod+b"},
    %{id: "sidebar", label: "Hide or show the sidebar", key: "mod+s"},
    %{id: "draft", label: "Put the draft aside or bring it back", key: "mod+d"},
    %{id: "diff", label: "Toggle diff", key: "mod+shift+d"},
    %{id: "inspector", label: "Toggle inspector", key: "mod+shift+i"},
    %{id: "model", label: "Switch model", key: "mod+shift+m"},
    %{id: "effort", label: "Switch effort", key: "mod+shift+e"},
    %{id: "permission", label: "Switch permission", key: "mod+shift+a"},
    %{id: "next_waiting", label: "Next waiting thread", key: "mod+alt+arrowdown"}
  ]

  @here [
    %{id: "shortcuts_plain", label: "Show the shortcuts", key: "?"},
    %{id: "compose", label: "Jump to the message field, or search", key: "/"},
    %{id: "stop", label: "Stop the turn", key: "."},
    %{id: "next_waiting_plain", label: "Next waiting thread", key: "] w"},
    %{id: "row_next", label: "Move to the next row", key: "j"},
    %{id: "row_previous", label: "Move to the previous row", key: "k"},
    %{id: "pin", label: "Pin or unpin the open thread", key: "p"},
    %{
      id: "approve",
      label: "Approve the focused item",
      key: "a",
      note: "A call you can't undo also needs Enter."
    },
    %{id: "deny", label: "Deny the focused item", key: "d"},
    %{id: "settle", label: "Settle the focused item", key: "s"},
    %{id: "open", label: "Open the focused item", key: "o"}
  ]

  @focus [
    %{id: "focus_next", label: "Next focus", key: "g d"},
    %{id: "focus_prev", label: "Previous focus", key: "g shift+d"}
  ]

  # The strip's tiles have a key each, which stays.
  @tiles Map.new(1..7, &{"focus_#{&1}", "g #{&1}"})

  @fixed [
    %{label: "Close what is open, or stop the turn", keys: ["escape"]},
    %{label: "Move to the next control", keys: ["tab"]},
    %{label: "Use the focused control, or send", keys: ["enter"]},
    %{label: "Back or forward", keys: ["mod+[", "mod+]"]},
    %{label: "Jump to a thread in the rail", keys: ["mod+1", "mod+9"], range: true},
    %{label: "Jump to a focus in the strip", keys: ["g 1", "g 7"], range: true}
  ]

  # What the system, a browser or the menu of Ontic.app does with a key, read after the key.
  @owned %{
    "mod+q" => "quits the app",
    "mod+w" => "closes the window",
    "mod+c" => "copies",
    "mod+v" => "pastes",
    "mod+x" => "cuts",
    "mod+a" => "selects all",
    "mod+z" => "undoes",
    "mod+y" => "redoes",
    "mod+r" => "reloads the page",
    "mod+h" => "hides the app",
    "mod+m" => "minimizes the window",
    "mod+n" => "opens a new window",
    "mod+t" => "opens a new tab",
    "mod+l" => "goes to the address",
    "mod+p" => "prints",
    "mod+f" => "finds in the page",
    "mod+g" => "finds the next match",
    "mod+o" => "opens a file",
    "mod+," => "opens the settings of the app",
    "mod+0" => "sets the page to its actual size",
    "mod+=" => "zooms in",
    "mod+plus" => "zooms in",
    "mod+-" => "zooms out",
    "mod+[" => "goes back",
    "mod+]" => "goes forward",
    "mod+{" => "switches tabs",
    "mod+}" => "switches tabs",
    "mod+`" => "switches windows",
    "mod+~" => "switches windows",
    "mod+#" => "takes a screenshot",
    "mod+$" => "takes a screenshot",
    "mod+%" => "takes a screenshot",
    "mod+shift+c" => "copies the address of the page",
    "mod+shift+g" => "finds the previous match",
    "mod+shift+h" => "goes home",
    "mod+shift+n" => "opens a private window",
    "mod+shift+p" => "opens a private window",
    "mod+shift+q" => "logs out of the computer",
    "mod+shift+r" => "reloads the page",
    "mod+shift+t" => "opens the last closed tab",
    "mod+shift+v" => "pastes plain text",
    "mod+shift+w" => "closes the window",
    "mod+shift+z" => "redoes",
    "mod+alt+c" => "opens the developer tools",
    "mod+alt+d" => "hides the Dock",
    "mod+alt+h" => "hides the other apps",
    "mod+alt+i" => "opens the developer tools",
    "mod+alt+j" => "opens the developer tools",
    "mod+alt+m" => "minimizes all windows",
    "mod+alt+u" => "shows the source of the page",
    "mod+alt+w" => "closes all windows",
    "mod+alt+shift+v" => "pastes plain text",
    "mod+alt+arrowleft" => "switches tabs",
    "mod+alt+arrowright" => "switches tabs"
  }

  @single ~r/^(shift\+[a-z]|[a-z0-9]|plus|[!-\/:-@\[-`{-~])\z/
  @held ~r/^mod\+(alt\+)?(shift\+[a-z]|[a-z0-9]|plus|[!-\/:-@\[-`{-~])\z/
  @arrow ~r/^mod\+alt\+(shift\+)?arrow(up|down|left|right)\z/
  # These start a shortcut of two keys, so neither is one alone.
  @starts ["g", "]"]

  @doc "What can be changed, in the groups the sheet and the settings page draw."
  @spec groups() :: [{String.t(), [action()]}]
  def groups do
    places =
      for chord <- Nav.static_chords(),
          do: %{id: "go_#{chord.key}", label: chord.label, key: "g " <> chord.chord}

    [{"Anywhere", @anywhere}, {"Here", @here}, {"Go to", places}, {"Focus", @focus}]
  end

  @doc "What no setting changes."
  def fixed, do: @fixed

  @doc "Every action that can be changed."
  @spec actions() :: [action()]
  def actions, do: Enum.flat_map(groups(), &elem(&1, 1))

  @doc "The key of each action now."
  @spec keys() :: %{String.t() => String.t()}
  def keys, do: in_force(Settings.Resolve.committed()["shortcuts"].value)

  @doc "The key of one action now."
  @spec key(String.t()) :: String.t()
  def key(id), do: Map.fetch!(keys(), id)

  @doc "The keys the page's script binds, with the words a hint shows on a Mac and elsewhere."
  def bindings do
    Map.new(Map.merge(keys(), @tiles), fn {id, key} ->
      {id, %{key: key, mac: words(key, :mac), pc: words(key, :pc)}}
    end)
  end

  @doc "The keys that hold with these saved changes."
  @spec in_force(term()) :: %{String.t() => String.t()}
  def in_force(saved) do
    saved = if is_map(saved), do: saved, else: %{}
    actions = actions()
    defaults = Map.new(actions, &{&1.id, &1.key})
    picks = for a <- actions, key = saved[a.id], fits?(a, key), into: %{}, do: {a.id, key}
    settle(picks, defaults)
  end

  # Two actions on one key: the changed ones go back to their defaults, which are all different.
  defp settle(picks, defaults) do
    keys = Map.merge(defaults, picks)

    shared =
      for {_key, [_, _ | _] = ids} <- Enum.group_by(keys, &elem(&1, 1), &elem(&1, 0)), do: ids

    case Map.drop(picks, List.flatten(shared)) do
      ^picks -> keys
      fewer -> settle(fewer, defaults)
    end
  end

  defp fits?(action, key), do: key == action.key or refusal(action, key) == nil

  @doc """
  Gives an action a key and saves it. Answers {:refused, why}, words that follow the key, when
  the key can't be used, and {:taken, other, swap?} when another action has it. With swap the
  other one gets this one's key.
  """
  @spec change(String.t(), String.t(), boolean()) ::
          :ok | {:refused, String.t()} | {:taken, action(), boolean()} | {:error, term()}
  def change(id, key, swap? \\ false) when is_binary(key) do
    actions = actions()

    case Enum.find(actions, &(&1.id == id)) do
      nil -> {:error, :unknown_action}
      action -> save(&place(&1, action, key, actions, swap?))
    end
  end

  defp place(keys, action, key, actions, swap?) do
    other = Enum.find(actions, &(&1.id != action.id and keys[&1.id] == key))
    why = if key != action.key, do: refusal(action, key)

    cond do
      why -> {:refused, why}
      other == nil -> {:ok, Map.put(keys, action.id, key)}
      not fits?(other, keys[action.id]) -> {:taken, other, false}
      swap? -> {:ok, Map.merge(keys, %{action.id => key, other.id => keys[action.id]})}
      true -> {:taken, other, true}
    end
  end

  @doc "Puts one action back on its default key, which another one can have by now."
  def reset(id, swap? \\ false) do
    case Enum.find(actions(), &(&1.id == id)) do
      nil -> {:error, :unknown_action}
      action -> change(id, action.key, swap?)
    end
  end

  @doc "Puts every action back on its default key."
  def reset_all, do: save(fn _keys -> {:ok, Map.new(actions(), &{&1.id, &1.key})} end)

  # Another change of the settings can land between the read and the write.
  defp save(build, tries \\ 2) do
    head = Settings.current(:workspace)
    saved = head && head.values["shortcuts"]
    saved = if is_map(saved), do: saved, else: %{}

    with {:ok, keys} <- build.(in_force(saved)) do
      defaults = Map.new(actions(), &{&1.id, &1.key})
      # What a newer release saved for an action of its own stays.
      changed = Map.reject(keys, fn {id, key} -> defaults[id] == key end)
      next = saved |> Map.drop(Map.keys(defaults)) |> Map.merge(changed)

      case next != saved &&
             Settings.put(:owner, :workspace, "shortcuts", next, (head && head.version) || 0) do
        false -> :ok
        {:ok, _} -> Settings.Resolve.catch_up()
        {:error, {:stale, _}} when tries > 1 -> save(build, tries - 1)
        error -> error
      end
    end
  end

  # Why this action can't have this key, or nil.
  defp refusal(action, key) do
    cond do
      not is_binary(key) or not String.valid?(key) ->
        "is no key"

      key == "control" ->
        "does not work here. Hold ⌘ instead"

      why = fixed_word(key) ->
        why

      why = @owned[key] ->
        why

      not written?(key) ->
        "can't be a shortcut. Use a letter, a number or a sign"

      action[:always] && not String.starts_with?(key, "mod+") ->
        "types in a text field. Hold ⌘ or Ctrl with it"

      true ->
        nil
    end
  end

  defp fixed_word(key) do
    last = key |> String.split(["+", " "]) |> List.last()

    cond do
      last in ~w(escape tab enter) -> "always stays as it is"
      key =~ ~r/^mod\+[1-9]$/ -> "jumps to a thread in the rail"
      key in Map.values(@tiles) -> "jumps to a focus in the strip"
      true -> nil
    end
  end

  defp written?(key) do
    # A + is written as plus.
    case if(String.ends_with?(key, "+"), do: [], else: String.split(key, " ")) do
      [first, second] when first in @starts -> second =~ @single
      [one] when one not in @starts -> one =~ @single or one =~ @held or one =~ @arrow
      _ -> false
    end
  end

  @signs_mac %{
    "mod" => "⌘",
    "alt" => "⌥",
    "shift" => "⇧",
    "control" => "Control",
    "escape" => "Esc",
    "enter" => "Enter"
  }
  @signs_pc %{"mod" => "Ctrl", "alt" => "Alt", "shift" => "Shift", "escape" => "Esc"}
  @signs %{
    "plus" => "+",
    "arrowup" => "↑",
    "arrowdown" => "↓",
    "arrowleft" => "←",
    "arrowright" => "→"
  }

  @doc "A key as a person reads it, on a Mac or elsewhere."
  @spec words(String.t(), :mac | :pc) :: String.t()
  def words(key, system) do
    {names, joint} = if system == :mac, do: {@signs_mac, " "}, else: {@signs_pc, "+"}

    key
    |> String.split(" ")
    |> Enum.map_join(" ", fn press ->
      {held, [last]} = press |> String.split("+") |> Enum.split(-1)
      # A letter after another key shows as it types: g D.
      if held == ["shift"] and byte_size(last) == 1,
        do: String.upcase(last),
        else: Enum.map_join(held ++ [last], joint, &word(&1, held != [], names))
    end)
  end

  defp word(part, held?, names) do
    names[part] || @signs[part] ||
      if(held? or String.length(part) > 1, do: String.capitalize(part), else: part)
  end
end
