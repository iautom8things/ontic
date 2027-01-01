defmodule Ontic.Cards.Model do
  @moduledoc """
  The owner's model for the questions they ask on a card, one per domain
  (ontic.attention.card_ask_model). On Automatic a question goes to the login and the model that
  raised the card, as `Ontic.Cards.Place` finds them.
  """
  alias Ontic.{Domains, House, Instances, JobModels}

  @doc "What the owner picked for each domain of this machine, Work first, as `Ontic.House.settings/0`."
  @spec settings() :: [map()]
  def settings,
    do:
      for(domain <- [:work, :personal], domain in Instances.local_domains(), do: setting(domain))

  @doc "What the owner picked for `domain`. Automatic is nil here, since it is each card's own."
  @spec setting(Domains.domain()) :: map()
  def setting(domain) do
    setting = JobModels.saved(:ask, domain, Domains.snapshot(domain))
    Map.merge(setting, %{automatic: nil, now: if(!setting.why, do: setting.saved)})
  end

  @doc "The logins the owner may pick for `domain`: those that can run with every tool off, as for the small jobs."
  @spec choices_for(Domains.domain()) :: [map()]
  defdelegate choices_for(domain), to: House

  @doc "Saves what the owner picked for each domain (`Ontic.JobModels.save/4`)."
  @spec save_picks([{Domains.domain(), JobModels.wanted()}]) :: :ok | {:error, String.t()}
  def save_picks(picks),
    do: JobModels.save(:ask, "the model for questions on a card", picks, &choices_for/1)
end
