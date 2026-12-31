defmodule Ontic.EventsStub do
  @moduledoc """
  A made-up service for tests of `Ontic.Events`. `install!/1` puts it in place and connects its
  logins. `read` is a function of the wanted filters and the cursor that answers as
  `c:Ontic.Events.Provider.read/3` does.
  """
  @behaviour Ontic.Events.Provider

  @accounts %{
    work: [%{workspace: "northstar", login: "robin"}],
    personal: [%{workspace: "home", login: "robin"}, %{workspace: "club", login: "robin"}]
  }

  def install!(read) do
    offer!(read)

    for {domain, accounts} <- @accounts,
        account <- accounts,
        do: {:ok, _source} = Ontic.Events.connect("harbor", account, domain)

    :ok
  end

  @doc "Puts the service in place, and none of its logins is connected."
  def offer!(read) do
    Ontic.TestEnv.put(__MODULE__, read)
    Ontic.TestEnv.put(Ontic.Events, providers: %{"harbor" => __MODULE__})
  end

  @doc "An event of the made-up service."
  def event(key, attrs \\ %{}) do
    Map.merge(
      %{
        key: key,
        at: ~U[2026-12-29 09:00:00.000000Z],
        kind: "message.created",
        resource: "release-ops",
        subject: "thread-1",
        actor: "Sam",
        text: "checkout-api is slow",
        url: "https://harbor.test/" <> key
      },
      Map.new(attrs)
    )
  end

  @impl true
  def accounts(domain), do: Ontic.Env.get(:events_stub_accounts, @accounts)[domain]

  @impl true
  def missing, do: Ontic.Env.get(:events_stub_missing)

  @impl true
  def kind_words("message.created"), do: "new message"
  def kind_words(_kind), do: nil

  @impl true
  def kinds, do: ~w(message.created message.edited)

  @impl true
  def resources(_account),
    do: {:ok, Ontic.Env.get(:events_stub_resources, ~w(release-ops deploy-log))}

  @impl true
  def check(_account, filter, _by),
    do: Ontic.Env.get(:events_stub_check, fn filter -> {:ok, filter} end).(filter)

  @impl true
  def principal(_account), do: Ontic.Env.get(:events_stub_principal, {:ok, "U-robin"})

  # A made-up mark for the next page.
  @impl true
  def restart(cursor), do: Map.delete(cursor, "next")

  @impl true
  def direct?(filter), do: Ontic.Events.Filter.all_direct?(filter)

  @impl true
  def fields, do: ~w(kinds resources subjects actors text_any)

  @impl true
  def read(_account, wanted, cursor), do: Ontic.Env.fetch!(__MODULE__).(wanted, cursor)
end
