defmodule Ontic.Instances.Harnesses do
  @moduledoc """
  Which programs Ontic uses on this machine (ontic.platform.enabled_harnesses).

  A program that is installed is on, until the owner turns it off in Settings, Profiles
  and models. The owner's word is in the workspace settings under `harnesses`, one `"on"`
  or `"off"` for each program they decided about. What is installed comes from the last scan
  of `Ontic.HostCatalog`, so asking looks at no file.

  The instance file's `enabled_harnesses` was written once, at setup, so what it leaves out
  is not off. It answers only until the first scan has. After that it says which programs were
  here from the start: one that is on only because a scan found it is `found?/1`, and what
  picks a program by itself takes it last (`Ontic.Domains.automatic?/2`).
  """
  alias Ontic.{HostCatalog, Repo, Settings}
  alias Ontic.Instances.Config

  @all [:claude, :codex, :antigravity, :grok]
  @words %{true => "on", false => "off"}

  @type state :: %{
          harness: Config.harness(),
          pick: :on | :off | nil,
          installed?: boolean() | nil,
          on?: boolean(),
          found?: boolean()
        }

  @doc "Every program Ontic knows, with the owner's word, whether it is installed and whether it is on."
  @spec states() :: [state()]
  def states do
    picks = picks()
    installed = HostCatalog.snapshot().installed || %{}
    listed = Config.get(:enabled_harnesses)

    for harness <- @all do
      pick = picks[Atom.to_string(harness)]
      installed? = installed[harness]
      here? = if is_nil(installed?), do: harness in listed or pick == "on", else: installed?

      %{
        harness: harness,
        pick: %{"on" => :on, "off" => :off}[pick],
        installed?: installed?,
        on?: here? and pick != "off",
        found?: is_nil(pick) and harness not in listed
      }
    end
  end

  @doc "The programs that are on and installed, those of the instance file first, in its order."
  @spec enabled() :: [Config.harness()]
  def enabled do
    on = for %{on?: true, harness: harness} <- states(), do: harness
    listed = Config.get(:enabled_harnesses)
    Enum.filter(listed, &(&1 in on)) ++ (on -- listed)
  end

  @doc "The programs the owner did not turn off, installed or not."
  @spec wanted() :: [Config.harness()]
  def wanted, do: for(%{pick: pick, harness: harness} <- states(), pick != :off, do: harness)

  @doc "Whether the owner turned `harness` off."
  @spec off?(atom()) :: boolean()
  def off?(harness), do: picks()[to_string(harness)] == "off"

  @doc "Whether `harness` is on only because a scan found it, with no word from the owner."
  @spec found?(atom()) :: boolean()
  def found?(harness), do: Enum.any?(states(), &(&1.harness == harness and &1.found?))

  @doc "Why nothing new starts on `harness`: the owner turned it off. Nil when they did not."
  @spec refusal(atom() | String.t()) :: String.t() | nil
  def refusal(harness) do
    if off?(harness) do
      label = Enum.find(@all, &(Atom.to_string(&1) == to_string(harness)))
      "#{Ontic.Harness.label(label)} is off. Turn it on in Settings → Profiles and models."
    end
  end

  @doc "Turns `harness` on or off. Only the owner can, and no agent's tool reaches it."
  @spec set(Ontic.Ledger.actor(), Config.harness(), boolean()) :: :ok | {:error, term()}
  def set(:owner, harness, on?) when harness in @all and is_boolean(on?) do
    with {:ok, _} <- save(harness, @words[on?], 2) do
      Settings.Resolve.catch_up()

      # A scan leaves out what a program that is off could say about its login. Agents and
      # threads that still name an old profile of it move now.
      if on? do
        HostCatalog.switched_on()
        Ontic.Agents.ProfileMoves.run()
      end

      HostCatalog.changed()
    end
  end

  def set(_agent_or_system, _harness, _on?), do: {:error, :owner_only}

  # Another change of the settings can land between the read and the write.
  defp save(harness, word, tries) do
    head = Settings.current(:workspace)
    saved = (head && head.values["harnesses"]) || %{}
    version = (head && head.version) || 0
    picks = Map.put(saved, Atom.to_string(harness), word)

    case Settings.put(:owner, :workspace, "harnesses", picks, version) do
      {:error, {:stale, _}} when tries > 1 -> save(harness, word, tries - 1)
      result -> result
    end
  end

  # bin/ontic-ship asks from a release eval, which has no database.
  defp picks do
    if GenServer.whereis(Repo.get_dynamic_repo()),
      do: Settings.Resolve.committed()["harnesses"].value,
      else: %{}
  end
end
