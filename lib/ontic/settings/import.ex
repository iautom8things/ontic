defmodule Ontic.Settings.Import do
  @moduledoc "One-time workspace setup. Keep this setup reads only selected host fields and profile mappings."
  alias Ontic.Instances.Config
  alias Ontic.Settings

  def initialize(actor, :solo_builder),
    do: initialize(actor, {:custom, %{"domains" => ["personal"]}})

  def initialize(actor, :dual_domain),
    do:
      initialize(
        actor,
        {:custom, %{"domains" => ["personal", "work"], "default_domain_focus" => "all"}}
      )

  def initialize(actor, {:custom, values}) when is_map(values),
    do: Settings.initialize(actor, values)

  def initialize(_, _), do: {:error, :invalid_settings}

  def keep_this_setup(actor), do: Settings.initialize(actor, :keep_this_setup)

  @doc false
  def snapshot do
    config = Config.current()

    profiles =
      for {{harness, name}, domain} <- Ontic.Domains.snapshot(nil).profiles,
          domain in config.domains do
        %{"harness" => to_string(harness), "name" => name, "domain" => to_string(domain)}
      end

    legacy? = config.seed_set in [:home, :work]

    values = %{
      "domains" => Enum.map(config.domains, &to_string/1),
      "enabled_harnesses" => Enum.map(config.enabled_harnesses, &to_string/1),
      "default_domain_focus" => to_string(config.default_domain_focus),
      "tailnet_opt_in" => config.tailnet_opt_in,
      "permission" => if(legacy?, do: "run_free", else: "ask"),
      "sandbox" => not legacy?
    }

    private = %{
      "host" => config.name,
      "seed_set" => to_string(config.seed_set),
      "profileless" => Ontic.Runtime.Profiles.profileless?(),
      "profiles" => Enum.sort(profiles)
    }

    {values, private}
  end
end
