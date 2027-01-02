defmodule Ontic.Safety.Switches do
  @moduledoc """
  What this machine does with linked machines unless the owner says otherwise on /settings/safety
  (ontic.web.shell.req.safety_page):

    * `:new_links`: the form for a new link starts with every right (`Ontic.Fleet.Links.form/1`).
    * `:setup_pages`: setup pages of linked machines open in a frame here (`OnticWeb.SetupPages`).

  Both are on until the owner turns them off. Only the owner can, and no agent has a tool for it.
  """
  alias Ontic.Settings

  @type name :: :new_links | :setup_pages

  @keys %{new_links: "new_links_allowed", setup_pages: "setup_pages_here"}

  @doc "Whether the switch is on."
  @spec on?(name()) :: boolean()
  def on?(name), do: Settings.Resolve.committed()[Map.fetch!(@keys, name)].value

  @doc "Turns it on or off for this machine, at once."
  @spec switch(Ontic.Ledger.actor(), name(), boolean()) :: :ok | {:error, term()}
  def switch(:owner, name, on?) when is_boolean(on?),
    do: Settings.put_now(:owner, Map.fetch!(@keys, name), on?)

  def switch(_agent_or_system, _name, _on?), do: {:error, :owner_only}

  @doc "Hears `{:safety_switched, name, on?}` when the owner used one."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic())

  @doc "Tells pages and open sockets which of them `changed`, as `Ontic.Settings.Resolve.diff/2` has it."
  @spec switched(map()) :: :ok
  def switched(changed) do
    for {name, key} <- @keys, %{after: %{value: on?}} <- [changed[key]] do
      Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:safety_switched, name, on?})
    end

    :ok
  end

  defp topic, do: Ontic.Env.test_topic("safety_switches")
end
