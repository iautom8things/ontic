defmodule Ontic.Harness.Models do
  @moduledoc """
  The one list of models and effort levels each harness offers, read by the
  agent page's Runs on picker (`OnticWeb.AgentLive.Grid`), `helpers.ask`'s
  description and its checks.

  The lists come from the harnesses themselves: Claude Code 2.1.337's
  `--help` (`--effort` low to max), Codex 0.173's `model/list` and agy's
  `session/new` config options (thought_level low to xhigh), recorded by
  the probes under test/fixtures. A harness's first model is its default.

  These static lists are the fallback. What a profile really offers comes
  from `Ontic.Harness.Models.Catalog`, which each session and the model-free
  refresher fill from the harness's own answer (ontic.helpers.models_catalog).
  `entries/2`, `models/2`, `entry/3` and `check/4` read the catalog first and
  fall back to the static list until a profile has been captured; `models/1`
  and `check/3` stay static for callers with no profile.
  """

  alias Ontic.Harness.Codex
  alias Ontic.Harness.Models.Catalog

  @models %{
    claude: ~w(opus fable sonnet haiku),
    codex:
      ~w(gpt-6.3-astra gpt-6.2-sol gpt-6.2-astra gpt-6.1-terra gpt-6.1-sol gpt-6-astra gpt-6-sol gpt-6-luna gpt-5.6-luna),
    antigravity: ~w(gemini-4-neon gemini-4-carbon gemini-4-hydrogen),
    grok: ~w(grok-4.7 grok-4.7-build-fast grok-4.6 grok-4.5)
  }

  @efforts %{
    claude: ~w(low medium high xhigh max),
    codex: ~w(low medium high xhigh max ultra persistent),
    antigravity: ~w(low medium high xhigh),
    grok: ~w(low medium high)
  }

  # How a model reads in a sentence: "Gemini 4 Neon", "GPT-6.2 Astra".
  @names %{
    "opus" => "Claude Opus",
    "sonnet" => "Claude Sonnet",
    "haiku" => "Claude Haiku",
    "fable" => "Claude Fable",
    "mythos" => "Claude Mythos"
  }

  # A full Claude model id, as a reply names it: claude-haiku-5-5,
  # claude-opus-4-1-20250805 or claude-opus-4-8[1m], the date and the
  # context suffix dropped.
  @claude_id ~r/\Aclaude-([a-z]+)-(\d+)(?:-(\d{1,2}))?(?:-\d{8})?(?:\[\w+\])?\z/

  @levels ~w(low medium high xhigh max ultra persistent)

  @type harness :: :claude | :codex | :antigravity | :grok

  @doc "The harnesses, in the order Ontic lists them."
  @spec harnesses() :: [harness()]
  def harnesses, do: [:claude, :codex, :antigravity, :grok]

  @doc "The models `harness` offers, its default first."
  @spec models(harness()) :: [String.t()]
  def models(harness), do: Map.fetch!(@models, harness)

  @doc "The effort levels `harness` takes, lowest first."
  @spec efforts(harness()) :: [String.t()]
  def efforts(harness), do: Map.fetch!(@efforts, harness)

  @doc "Every effort level any harness takes, lowest first."
  @spec levels() :: [String.t()]
  def levels, do: @levels

  @doc """
  The effort level a move to `harness` keeps: `effort` when the harness
  takes it, else nil, the harness's own default. Takes and answers the
  level as a string or an atom, as it came.
  """
  @spec keep_effort(harness(), String.t() | atom() | nil) :: String.t() | atom() | nil
  def keep_effort(_harness, nil), do: nil

  def keep_effort(harness, effort) do
    if to_string(effort) in efforts(harness), do: effort
  end

  @doc ~s(How an effort level reads on a control: "Low", "Extra high", or "Default" for nil.)
  @spec effort_label(String.t() | atom() | nil) :: String.t()
  def effort_label(nil), do: "Default"
  def effort_label(effort) when is_atom(effort), do: effort_label(Atom.to_string(effort))
  def effort_label("xhigh"), do: "Extra high"
  def effort_label(effort), do: String.capitalize(effort)

  @doc """
  How an effort level reads where Default can name what it runs at:
  nil with a known `default` reads "Default (High)", nil with none plain
  "Default", and a level as `effort_label/1` reads it.
  """
  @spec effort_label(String.t() | atom() | nil, String.t() | nil) :: String.t()
  def effort_label(nil, default) when is_binary(default),
    do: "Default (#{effort_label(default)})"

  def effort_label(effort, _default), do: effort_label(effort)

  @doc """
  The level Default runs `model` at on `harness` and `profile`, or nil
  when Ontic cannot tell. It reads the model's catalog entry, which holds
  what the harness reported (Codex's `defaultReasoningEffort`, an ACP
  agent's current `thought_level` or `reasoning_effort`) or, for Claude,
  the profile's own `effortLevel` from its `settings.json`, filled when the
  catalog captured it (`Ontic.Harness.Models.Catalog`).
  """
  @spec default_effort(harness(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def default_effort(harness, profile, model) do
    case entry(harness, profile, model) do
      %{default_effort: level, efforts: levels} when is_binary(level) ->
        if level in levels, do: level

      _unknown ->
        nil
    end
  end

  @doc "The model a harness runs when none is named: its first."
  @spec default_model(harness()) :: String.t()
  def default_model(harness), do: hd(models(harness))

  @doc """
  Checks a model and an effort level against what `harness` offers. A nil
  model takes the harness's default and a nil level stays nil. Answers
  `{:ok, model, effort}` or `{:error, message}` naming what it takes.
  """
  @spec check(harness(), String.t() | nil, String.t() | nil) ::
          {:ok, String.t(), String.t() | nil} | {:error, String.t()}
  def check(harness, model, effort) do
    model = model || default_model(harness)

    cond do
      model not in models(harness) ->
        {:error, "#{name(harness)} has no model #{model}. It takes #{sentence(models(harness))}."}

      effort != nil and effort not in efforts(harness) ->
        {:error,
         "#{name(harness)} has no effort level #{effort}. It takes #{sentence(efforts(harness))}."}

      true ->
        {:ok, model, effort}
    end
  end

  @typedoc """
  One model a harness profile offers, as `Ontic.Harness.Models.Catalog`
  keeps it: its id, its short label ("Opus 5.5"), the effort levels it
  takes (only those in `levels/0`), its default level, whether it runs
  fast (`fast?`), the service tiers Ontic can send for it beside the
  default (`tiers`, each `%{id, name}`), its default tier, the access
  program Daybreak asks for on this login (`daybreak`, nil without one), and
  whether it is an older version (`older?`) or hidden from pickers (`hidden?`).
  """
  @type entry :: %{
          id: String.t(),
          label: String.t(),
          efforts: [String.t()],
          default_effort: String.t() | nil,
          fast?: boolean(),
          tiers: [%{id: String.t(), name: String.t()}],
          default_tier: String.t() | nil,
          daybreak: String.t() | nil,
          older?: boolean(),
          hidden?: boolean()
        }

  @doc """
  The models `harness` offers on `profile`, its default first: what the
  catalog captured from that profile, else the static list.
  """
  @spec entries(harness(), String.t() | nil) :: [entry()]
  def entries(harness, profile) do
    case profile && Catalog.entries(harness, profile) do
      [_ | _] = entries -> Enum.reject(entries, & &1.hidden?)
      _ -> static_entries(harness)
    end
  end

  @doc "The model ids `harness` offers on `profile`, its default first."
  @spec models(harness(), String.t() | nil) :: [String.t()]
  def models(harness, profile), do: Enum.map(entries(harness, profile), & &1.id)

  @doc """
  The entry for `model` on `harness` and `profile`: the catalog's, else the
  static fallback's, else nil for a model neither lists.
  """
  @spec entry(harness(), String.t() | nil, String.t() | nil) :: entry() | nil
  def entry(_harness, _profile, nil), do: nil

  def entry(harness, profile, model) do
    Enum.find(entries(harness, profile), &(&1.id == model)) ||
      Enum.find(static_entries(harness), &(&1.id == model))
  end

  @doc """
  The effort levels `model` takes on `harness` and `profile`: its catalog
  entry's (empty when the model takes none), else the harness's.
  """
  @spec efforts(harness(), String.t() | nil, String.t() | nil) :: [String.t()]
  def efforts(harness, profile, model) do
    case entry(harness, profile, model) do
      %{efforts: efforts} -> efforts
      nil -> efforts(harness)
    end
  end

  @doc """
  The service tiers Ontic can send for `model` beside the default, each
  `%{id, name}`. Empty when the model has none, so no Fast control shows.
  """
  @spec tiers(harness(), String.t() | nil, String.t() | nil) :: [map()]
  def tiers(harness, profile, model) do
    case entry(harness, profile, model) do
      %{tiers: tiers} -> tiers
      nil -> []
    end
  end

  @doc """
  The access program Daybreak asks Codex for with `model` on `profile`
  ("daybreakBlue"), or nil where that login has none for it.
  """
  @spec daybreak(harness(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def daybreak(harness, profile, model) do
    case entry(harness, profile, model) do
      %{daybreak: program} -> program
      nil -> nil
    end
  end

  @doc "The models `profile` has Daybreak for, the newest first."
  @spec with_daybreak(harness(), String.t() | nil) :: [String.t()]
  def with_daybreak(harness, profile) do
    # nil sorts below every version.
    for(%{daybreak: "" <> _, id: id} <- entries(harness, profile), do: id)
    |> Enum.sort_by(&Codex.model_version/1, :desc)
  end

  @doc """
  Checks a model and effort level as `check/3` does, against what `harness`
  offers on `profile`: the catalog's models and the static ones both pass,
  so a catalog not captured yet never refuses a static model, and the
  effort must be one the picked model takes.
  """
  @spec check(harness(), String.t() | nil, String.t() | nil, String.t() | nil) ::
          {:ok, String.t(), String.t() | nil} | {:error, String.t()}
  def check(harness, profile, model, effort) do
    known = Enum.uniq(models(harness, profile) ++ models(harness))
    model = model || hd(known)
    levels = efforts(harness, profile, model)

    cond do
      model not in known ->
        {:error, "#{name(harness)} has no model #{model}. It takes #{sentence(known)}."}

      effort != nil and levels == [] ->
        {:error, "#{label(harness, profile, model)} takes no effort level. Pick Default."}

      effort != nil and effort not in levels ->
        {:error,
         "#{label(harness, profile, model)} has no effort level #{effort}. It takes #{sentence(levels)}."}

      true ->
        {:ok, model, effort}
    end
  end

  @doc """
  How a model reads on a control: the catalog's label for it on `harness`
  and `profile` ("Opus 5.5", "Mythos 5.2"), else `label/1`.
  """
  @spec label(harness(), String.t() | nil, String.t()) :: String.t()
  def label(harness, profile, model) do
    case entry(harness, profile, model) do
      %{label: label} when is_binary(label) and label != "" -> label
      _ -> label(model)
    end
  end

  @doc "The static fallback's entries for `harness`, as `entries/2` answers them."
  @spec static_entries(harness()) :: [entry()]
  def static_entries(:codex) do
    data = for id <- models(:codex), do: %{"model" => id}
    levels = efforts(:codex)
    Enum.map(Codex.model_entries(data), &%{&1 | efforts: levels})
  end

  def static_entries(harness) do
    for model <- models(harness) do
      %{
        id: model,
        label: label(model),
        efforts: efforts(harness),
        default_effort: nil,
        fast?: false,
        tiers: [],
        default_tier: nil,
        daybreak: nil,
        older?: false,
        hidden?: false
      }
    end
  end

  @doc ~s(A model's one word, for a tight line: "Opus" for claude-opus-5-5, "Neon" for gemini-4-neon, "Astra" for gpt-6.3-astra.)
  @spec short(String.t()) :: String.t()
  def short(model) do
    words = label(model)

    words
    |> String.split()
    |> Enum.reject(&(&1 =~ ~r/\d/))
    |> List.last(words)
  end

  @doc ~s(How a model reads in a sentence: "Gemini 4 Neon" for gemini-4-neon, "GPT-6.2 Astra" for gpt-6.2-astra, "Claude Haiku 5.5" for claude-haiku-5-5.)
  @spec label(String.t()) :: String.t()
  def label(model) do
    case Regex.run(@claude_id, model, capture: :all_but_first) do
      [family, major | minor] -> claude_label(family, major, minor)
      nil -> name_label(model)
    end
  end

  defp claude_label(family, major, minor) do
    version = Enum.join([major | Enum.reject(minor, &(&1 == ""))], ".")
    "Claude #{String.capitalize(family)} #{version}"
  end

  defp name_label(model) do
    Map.get_lazy(@names, model, fn ->
      model
      |> String.split("-")
      |> Enum.map_join(" ", &word/1)
      |> String.replace(~r/^GPT /, "GPT-")
    end)
  end

  defp word("gpt"), do: "GPT"
  defp word(word), do: String.capitalize(word)

  @doc ~s(A model and the effort it was given, for a tooltip: "Claude Opus 5.5 · High", the model alone at its default effort, nil with no model.)
  @spec with_effort(String.t() | nil, String.t() | atom() | nil) :: String.t() | nil
  def with_effort(model, _effort) when model in [nil, ""], do: nil
  def with_effort(model, nil), do: label(model)
  def with_effort(model, effort), do: "#{label(model)} · #{effort_label(effort)}"

  @doc "How a harness reads: Claude, Codex, Antigravity or Grok."
  @spec name(harness()) :: String.t()
  def name(:claude), do: "Claude"
  def name(:codex), do: "Codex"
  def name(:antigravity), do: "Antigravity"
  def name(:grok), do: "Grok"

  @doc "A list in words: \"low, medium or high\"."
  @spec sentence([String.t()]) :: String.t()
  def sentence([one]), do: one

  def sentence(list) do
    {init, [last]} = Enum.split(list, -1)
    Enum.join(init, ", ") <> " or " <> last
  end
end
