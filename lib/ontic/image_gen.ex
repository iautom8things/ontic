defmodule Ontic.ImageGen do
  @moduledoc """
  Where `media.generate_image` makes its images (ontic.tools.image_gen_setting): for each domain
  Automatic, Off or one Codex or Grok login, a row of `Ontic.JobModel` like the owner's other
  picks. Until they save one it is on Automatic.

    * Automatic runs on the first installed profile that can make images: Codex's, then Grok's, a
      profile of the thread's own domain first within each harness. It sends a personal thread to
      a work profile only on a machine with no other login (`Ontic.Domains.serves?/2`).
    * A login the owner picked makes the images of its domain. While it cannot run, Automatic does.
    * Off, or no profile that may run, means no backend: the tool is not listed and a call is
      refused.

  Each harness makes images on the owner's own subscription with its built-in
  tool, through `Ontic.ImageGen.Runner`, with no API key of Ontic's.
  Antigravity is not one: headless `agy -p` cannot limit its tools to
  `image-generator` without auto-approving every tool, which Ontic never
  does (`Ontic.Harness.Antigravity`).
  """
  alias Ontic.{Domains, Instances, JobModels}
  alias Ontic.Runtime.Profiles

  @harnesses [:codex, :grok]
  # No program lets anybody choose its picture model, so a pick names its own one.
  @model "default"

  @type backend :: %{harness: atom(), profile: String.t(), model: String.t() | nil}

  @doc "The harnesses that make images, in Automatic's order."
  @spec harnesses() :: [atom()]
  def harnesses, do: @harnesses

  @doc "The model that a pick of `harness` and a profile names: the program's own picture model."
  @spec model() :: String.t()
  def model, do: @model

  @doc "What the owner picked for each domain of this machine, Work first, as `Ontic.House.settings/0`."
  @spec settings() :: [map()]
  def settings,
    do:
      for(domain <- [:work, :personal], domain in Instances.local_domains(), do: setting(domain))

  @doc "What the owner picked for `domain`, what Automatic is, and which of them runs."
  @spec setting(Domains.domain()) :: map()
  def setting(domain) do
    marks = Domains.snapshot(domain)
    setting = JobModels.saved(:pictures, domain, marks)
    automatic = automatic(domain, choices(marks))

    now =
      cond do
        setting.turned_off? -> nil
        setting.saved && !setting.why -> setting.saved
        true -> automatic
      end

    Map.merge(setting, %{automatic: automatic, now: now})
  end

  @doc """
  The profiles images may run on, in Automatic's order, as `%{harness:,
  profile:, domain:}`: each installed Codex and Grok profile of a harness
  this host runs that the owner left on.
  """
  @spec choices() :: [map()]
  def choices(domains \\ Domains.snapshot(nil)) do
    for harness <- @harnesses,
        Instances.harness_enabled?(harness),
        profile <- Profiles.list(harness),
        Profiles.installed?(harness, profile),
        not Domains.disabled?(domains, {harness, profile}) do
      domain = Domains.mapped_domain(domains, {harness, profile}) || :work

      %{
        harness: harness,
        profile: profile,
        domain: domain,
        automatic?: Domains.automatic?(domains, {harness, profile}),
        found?: Instances.Harnesses.found?(harness)
      }
    end
  end

  @doc "The profiles the owner may pick for `domain`: of `choices/1`, those not marked with the other one."
  @spec choices_for(Domains.domain()) :: [map()]
  def choices_for(domain) do
    marks = Domains.snapshot(domain)

    for choice <- choices(marks),
        JobModels.offered?(marks, domain, {choice.harness, choice.profile}),
        do: Map.take(choice, [:harness, :profile, :domain])
  end

  @doc """
  The backend a thread of `domain` makes images on, or nil when it is Off or nothing may run.
  `domain` nil reads as the host's own: work on a host that serves work only, else personal.
  """
  @spec resolve(Domains.domain() | nil) :: backend() | nil
  def resolve(domain) do
    with %{} = now <- setting(domain || host_domain()).now,
         do: %{
           harness: now.harness,
           profile: now.profile,
           model: if(now.model != @model, do: now.model)
         }
  end

  @doc false
  @spec automatic(Domains.domain(), [map()]) :: map() | nil
  def automatic(domain, choices) do
    choices
    |> Enum.filter(&(&1.automatic? and Domains.serves?(domain, {&1.harness, &1.profile})))
    |> Enum.sort_by(
      &{&1.found?, Enum.find_index(@harnesses, fn h -> h == &1.harness end), &1.domain != domain}
    )
    |> case do
      [choice | _] ->
        %{harness: choice.harness, profile: choice.profile, model: @model, saved?: false}

      [] ->
        nil
    end
  end

  @doc "Whether a thread of `domain` has a backend, so the tool is listed."
  @spec available?(Domains.domain() | nil) :: boolean()
  def available?(domain), do: resolve(domain) != nil

  defp host_domain, do: if(Instances.work_default?(), do: :work, else: :personal)

  @doc "Saves what the owner picked for each domain (`Ontic.JobModels.save/4`)."
  @spec save_picks([{Domains.domain(), JobModels.wanted()}]) :: :ok | {:error, String.t()}
  def save_picks(picks), do: JobModels.save(:pictures, "pictures", picks, &choices_for/1)
end
