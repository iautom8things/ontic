defmodule Ontic.ImageGen do
  @moduledoc """
  Where `media.generate_image` makes its images (ontic.tools.image_gen_setting):
  one setting per host, Auto, Off or one Codex or Grok profile, saved as
  one ledger change by the owner. Until they save one it reads Auto.

    * Auto runs on the first installed profile that can make images:
      Codex's, then Grok's, a profile of the thread's own domain first
      within each harness.
    * Every pick obeys the launch rule (`Ontic.Domains.allowed?/2`): a
      personal thread never runs on a work profile, so a work-only custom
      pick leaves personal threads with no backend. A host that serves
      work only refuses personal profiles, as Ontic's own model does.
    * Off, or no profile that may run, means no backend: the tool is not
      listed and a call is refused.

  Each harness makes images on the owner's own subscription with its built-in
  tool, through `Ontic.ImageGen.Runner`, with no API key of Ontic's.
  Antigravity is not one: headless `agy -p` cannot limit its tools to
  `image-generator` without auto-approving every tool, which Ontic never
  does (`Ontic.Harness.Antigravity`).
  """
  alias Ontic.{Domains, Instances, Ledger, Repo}
  alias Ontic.ImageGen.Pick
  alias Ontic.Runtime.Profiles

  @harnesses [:codex, :grok]

  @type mode :: :auto | :custom | :off
  @type setting :: %{
          mode: mode(),
          harness: atom() | nil,
          profile: String.t() | nil,
          model: String.t() | nil,
          saved?: boolean()
        }
  @type backend :: %{harness: atom(), profile: String.t(), model: String.t() | nil}

  @doc "The harnesses that make images, in Auto's order."
  @spec harnesses() :: [atom()]
  def harnesses, do: @harnesses

  @doc "The setting now: the owner's saved one, else Auto."
  @spec setting() :: setting()
  def setting do
    case Repo.get(Pick, true) do
      %Pick{} = row ->
        %{
          mode: row.mode,
          harness: row.harness,
          profile: row.profile,
          model: row.model,
          saved?: true
        }

      nil ->
        %{mode: :auto, harness: nil, profile: nil, model: nil, saved?: false}
    end
  end

  @doc """
  The profiles images may run on, in Auto's order, as `%{harness:,
  profile:, domain:, refusal:}`: each installed Codex and Grok profile of
  a harness this host runs. A host that serves work
  only refuses a personal profile, with its reason.
  """
  @spec choices() :: [map()]
  def choices(domains \\ Domains.snapshot(nil)) do
    work_host? = Instances.work_default?()

    for harness <- @harnesses,
        Instances.harness_enabled?(harness),
        profile <- Profiles.list(harness),
        Profiles.installed?(harness, profile),
        not Domains.disabled?(domains, {harness, profile}) do
      domain = Domains.mapped_domain(domains, {harness, profile}) || :work

      refusal =
        if work_host? and domain == :personal,
          do: "This machine serves work only, so it runs work profiles only."

      %{harness: harness, profile: profile, domain: domain, refusal: refusal}
    end
  end

  @doc """
  The backend a thread of `domain` makes images on, or nil: nil when the
  setting is Off, when a custom pick may not run that domain or is gone,
  and when Auto finds no profile that may. `domain` nil reads as the
  host's own: work on a host that serves work only, else personal, the
  stricter rule, as the settings card shows it.
  """
  @spec resolve(Domains.domain() | nil, setting()) :: backend() | nil
  def resolve(domain, setting \\ setting()), do: resolve(domain, setting, choices())

  @doc false
  @spec resolve(Domains.domain() | nil, setting(), [map()]) :: backend() | nil
  def resolve(_domain, %{mode: :off}, _choices), do: nil

  def resolve(domain, %{mode: :custom} = setting, choices) do
    domain = domain || host_domain()

    if Enum.any?(choices, &(usable?(&1, domain) and same?(&1, setting))),
      do: %{harness: setting.harness, profile: setting.profile, model: setting.model}
  end

  def resolve(domain, %{mode: :auto}, choices) do
    domain = domain || host_domain()

    choices
    |> Enum.filter(&usable?(&1, domain))
    |> Enum.sort_by(
      &{Enum.find_index(@harnesses, fn h -> h == &1.harness end), &1.domain != domain}
    )
    |> case do
      [choice | _] -> %{harness: choice.harness, profile: choice.profile, model: nil}
      [] -> nil
    end
  end

  @doc "Whether a thread of `domain` has a backend, so the tool is listed."
  @spec available?(Domains.domain() | nil) :: boolean()
  def available?(domain), do: resolve(domain) != nil

  defp host_domain, do: if(Instances.work_default?(), do: :work, else: :personal)

  defp usable?(choice, domain),
    do: choice.refusal == nil and (domain == :work or choice.domain == :personal)

  defp same?(choice, setting),
    do: choice.harness == setting.harness and choice.profile == setting.profile

  @doc """
  The setting's words on the card: "Auto (Codex · personal)", "Off", or
  the profile it names. Auto with nothing to run on says so.
  """
  @spec label(setting(), [map()]) :: String.t()
  def label(setting, choices \\ choices())

  def label(%{mode: :off}, _choices), do: "Off"

  def label(%{mode: :auto} = setting, choices) do
    case resolve(nil, setting, choices) do
      nil -> "Auto (no profile can make images yet)"
      backend -> "Auto (#{pair(backend)})"
    end
  end

  def label(%{mode: :custom} = setting, _choices), do: pair(setting)

  defp pair(%{harness: harness, profile: profile}),
    do: "#{Ontic.Harness.label(harness)} · #{profile}"

  @doc """
  Saves the owner's setting as one ledger change: `:auto`, `:off`, or
  `{harness, profile}` naming one of `choices/0` with no refusal.
  """
  @spec save(:auto | :off | {atom() | String.t(), String.t()}) ::
          {:ok, setting()} | {:error, String.t()}
  def save(mode) when mode in [:auto, :off],
    do: write(mode, nil, nil, "Set image generation to #{mode}")

  def save({harness, profile}) do
    harness = to_harness(harness)
    choice = Enum.find(choices(), &(&1.harness == harness and &1.profile == profile))

    cond do
      choice == nil -> {:error, "That profile cannot make images here."}
      choice.refusal -> {:error, choice.refusal}
      true -> write(:custom, harness, profile, "Set image generation to #{pair(choice)}")
    end
  end

  defp write(mode, harness, profile, reason) do
    :owner
    |> Ledger.transact(reason, fn _change ->
      (Repo.get(Pick, true) || %Pick{id: true})
      |> Pick.change(mode, harness, profile)
      |> Repo.insert_or_update()
    end)
    |> case do
      {:ok, {_change, _row}} -> {:ok, setting()}
      {:error, reason} -> {:error, "The setting did not save: #{inspect(reason)}"}
    end
  end

  defp to_harness(harness) when is_atom(harness), do: harness

  defp to_harness(harness) when is_binary(harness),
    do: Enum.find(@harnesses, &(Atom.to_string(&1) == harness))
end
