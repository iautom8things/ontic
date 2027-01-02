defmodule Ontic.Safety.Switches do
  @moduledoc """
  What this machine allows unless the owner says otherwise on /settings/safety
  (ontic.web.shell.req.safety_page):

    * `:ask_first`: an agent that asks first can start one that runs free
      (`Ontic.Safety.AskFirst`).
    * `:new_links`: the form for a new link starts with every right (`Ontic.Fleet.Links.form/1`).
    * `:setup_pages`: setup pages of linked machines open in a frame here (`OnticWeb.SetupPages`).
    * `:linked_facts`: what the owner confirmed on a linked machine counts as confirmed here, and
      that machine can end a fact that they confirmed here (`Ontic.Ontology.Sync.Said`). Turning
      it on lets in what waited.

  All are on until the owner turns them off. Only the owner can, and no agent has a tool for it.
  """
  alias Ontic.Ontology.Sync
  alias Ontic.Settings

  @type name :: :ask_first | :new_links | :setup_pages | :linked_facts

  @keys %{
    ask_first: "ask_first_starts_free",
    new_links: "new_links_allowed",
    setup_pages: "setup_pages_here",
    linked_facts: "linked_facts_confirmed"
  }

  @doc "The workspace setting that holds it."
  @spec key(name()) :: String.t()
  def key(name), do: Map.fetch!(@keys, name)

  @doc "Whether the switch is on."
  @spec on?(name()) :: boolean()
  def on?(name), do: Settings.Resolve.committed()[key(name)].value

  @doc "Turns it on or off for this machine, at once."
  @spec switch(Ontic.Ledger.actor(), name(), boolean()) :: :ok | {:error, term()}
  def switch(:owner, name, on?) when is_boolean(on?) do
    with :ok <- Settings.put_now(:owner, key(name), on?) do
      if name == :linked_facts and on?, do: Sync.let_in(:owner), else: :ok
    end
  end

  def switch(_agent_or_system, _name, _on?), do: {:error, :owner_only}

  @doc """
  Hears `{:safety_switched, name, on?}` when the owner used one. The name is `:run_free` for
  `Ontic.Safety.AskFirst.switch/2` and `:preset` once `Ontic.Safety.Presets.set/2` set one.
  """
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic())

  @doc "Tells pages and open sockets which of them `changed`, as `Ontic.Settings.Resolve.diff/2` has it."
  @spec switched(map()) :: :ok
  def switched(changed) do
    for {name, key} <- @keys, %{after: %{value: on?}} <- [changed[key]], do: tell(name, on?)

    :ok
  end

  @doc "Tells them of one."
  @spec tell(name() | :run_free | :preset, boolean()) :: :ok | {:error, term()}
  def tell(name, on?),
    do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:safety_switched, name, on?})

  defp topic, do: Ontic.Env.test_topic("safety_switches")
end
