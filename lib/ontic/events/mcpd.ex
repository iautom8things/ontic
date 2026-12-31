defmodule Ontic.Events.Mcpd do
  @moduledoc """
  What the adapters that read through mcpd share (ontic.events.mcpd). mcpd holds the logins of
  this machine, and one mount of it is one login here. Neither call prompts anybody.
  """
  alias Ontic.Events.Provider
  alias Ontic.Instances
  alias Ontic.Mcpd.Client
  alias Ontic.Runtime.Profiles

  @ask_again_seconds 600
  # Without an answer nothing is known, as while mcpd starts.
  @no_answer_seconds 60
  # Only a person can help with these, or another machine that has the same login.
  @sign_in ~w(needs_sign_in auth_failed credential_unavailable mount_disabled not_configured)

  @doc """
  The mounts of `service`, each as a login. None when mcpd does not answer, as `missing/1` says.
  `needs` is an operation and the note for a login whose mcpd is older and lacks it.
  """
  @spec accounts(String.t(), {String.t(), String.t()} | nil) :: [Provider.account()]
  def accounts(service, needs \\ nil),
    do:
      for(
        %{"provider" => ^service} = mount <- mounts(),
        do: mount |> account() |> noted(mount, needs)
      )

  defp noted(%{error: _words} = account, _mount, _needs), do: account
  defp noted(account, _mount, nil), do: account

  defp noted(account, mount, {operation, note}) do
    if operation in List.wrap(mount["capabilities"]),
      do: account,
      else: Map.put(account, :note, note)
  end

  defp account(%{"state" => "ready", "tenant_id" => tenant, "mount" => mount})
       when is_binary(tenant),
       do: %{workspace: tenant, login: mount}

  defp account(%{"mount" => mount} = status) do
    code = status["error_code"] || status["state"]
    %{workspace: nil, login: mount, error: helps(status["provider"], code, mount)}
  end

  @doc """
  Why mcpd names no login of `service`, and the step that helps, for a person. nil when it names
  one.
  """
  @spec missing(String.t()) :: Provider.missing() | nil
  def missing(service) do
    case Client.events_probe() do
      {:ok, %{"mounts" => mounts}} ->
        if Enum.all?(mounts, &(&1["provider"] != service)),
          do:
            {:absent,
             "mcpd has no mount for #{name(service)} on this machine. Add one to its config first."}

      _no_answer ->
        {:failing, "mcpd does not answer on this machine. Check that it runs, then ask again."}
    end
  end

  @doc "Who `account` is at its service, by the id the service gives. nil when it does not say."
  @spec principal(Provider.account()) :: {:ok, String.t() | nil} | {:error | :sign_in, String.t()}
  def principal(%{login: mount}) do
    case Client.events_probe(mount: mount) do
      {:ok, %{"mounts" => [%{"state" => "ready"} = status]}} -> {:ok, status["principal_id"]}
      {:ok, %{"mounts" => [status]}} -> {kind(status), account(status)[:error]}
      {:error, {:refused, _code, words}} -> {:error, words}
      {:error, {_kind, words}} -> {:error, words}
      _other -> {:error, "mcpd gave an answer Ontic does not understand."}
    end
  end

  defp kind(%{"state" => "needs_sign_in"}), do: :sign_in
  defp kind(%{"error_code" => code}) when code in @sign_in, do: :sign_in
  defp kind(_status), do: :error

  defp mounts do
    case Client.events_probe() do
      {:ok, %{"mounts" => mounts}} ->
        remember(MapSet.new(mounts, & &1["provider"]))
        mounts

      _no_answer ->
        {services, _asked} = :persistent_term.get(key(), {MapSet.new(), nil})
        soon = now() - @ask_again_seconds + @no_answer_seconds
        :persistent_term.put(key(), {services, soon})
        []
    end
  end

  @doc """
  One page of `operation` with `account`'s mount. A mount that belongs to another workspace by
  now is an error, so nobody hears of a place they did not subscribe to. So is one that reads as
  somebody else than `account`'s `principal`, when it has one.
  """
  @spec read(String.t(), Provider.account(), String.t(), map()) ::
          {:ok, map()} | {:error | :sign_in, String.t()} | {:wait, pos_integer(), String.t()}
  def read(service, account, operation, params) do
    with {:refused, _code, words} <- ask(service, account, operation, params), do: {:error, words}
  end

  @doc "As `read/4`, for an adapter that goes on after some refusals. It gets mcpd's code for each."
  @spec ask(String.t(), Provider.account(), String.t(), map()) ::
          {:ok, map()}
          | {:refused, String.t(), String.t()}
          | {:error | :sign_in, String.t()}
          | {:wait, pos_integer(), String.t()}
  def ask(service, %{workspace: workspace, login: mount} = account, operation, params) do
    count(account, 1)

    case Client.events_read(%{"mount" => mount, "operation" => operation, "params" => params}) do
      {:ok, %{"tenant_id" => ^workspace, "items" => items} = page} when is_list(items) ->
        same_person(service, account, page)

      {:ok, %{"tenant_id" => other}} ->
        {:error,
         "The login #{mount} belongs to #{other} now. End this subscription and start a new one."}

      {:ok, _page} ->
        {:error, "mcpd gave an answer Ontic does not understand."}

      {:error, {:wait, seconds, _words}} ->
        count(account, 2)
        {:wait, seconds, "#{name(service)} asked for a pause."}

      {:error, {:refused, code, words}} when code in @sign_in ->
        {:sign_in, words(service, code, words, mount)}

      {:error, {:refused, code, words}} ->
        {:refused, code, words(service, code, words, mount)}

      {:error, {_kind, words}} ->
        {:error, words}
    end
  end

  @doc """
  `account` with a count of its requests, and what `fun` answers with it. The count comes as
  `{requests, pauses}`, also when a request failed.
  """
  @spec counted(Provider.account(), (Provider.account() -> answer)) ::
          {answer, {non_neg_integer(), non_neg_integer()}}
        when answer: term()
  def counted(account, fun) do
    asked = :counters.new(2, [])
    answer = fun.(Map.put(account, :asked, asked))
    {answer, {:counters.get(asked, 1), :counters.get(asked, 2)}}
  end

  defp count(%{asked: asked}, which), do: :counters.add(asked, which, 1)
  defp count(_account, _which), do: :ok

  defp same_person(service, %{principal: principal}, page) do
    case page["principal_id"] do
      ^principal ->
        {:ok, page}

      nil ->
        {:error, "mcpd on #{Instances.name()} does not say who is signed in. Update it there."}

      _other ->
        {:sign_in,
         "#{String.capitalize(service)} on #{Instances.name()} is signed in as somebody else now. " <>
           "To go on as this person, turn it off and on there in Settings, under Services."}
    end
  end

  defp same_person(_service, _account, page), do: {:ok, page}

  # mcpd's other sentences are its own and hold nothing of the service.
  defp words(service, code, _words, mount) when code in @sign_in,
    do: helps(service, code, mount)

  defp words(_service, _code, words, _mount), do: words

  # What is wrong with a mount, and the one step that helps.
  defp helps(service, "needs_sign_in", mount),
    do: "#{name(service)} needs a sign-in on #{Instances.name()}. #{warm(mount)}"

  defp helps(service, "auth_failed", mount),
    do: "#{name(service)} refused this login. Renew its token in 1Password first. #{warm(mount)}"

  defp helps(service, "credential_unavailable", mount),
    do: "mcpd could not get the login of #{name(service)} from 1Password. #{warm(mount)}"

  defp helps(service, "mount_disabled", _mount),
    do: "The mount for #{name(service)} is turned off in mcpd. Turn it on there, then ask again."

  defp helps(service, "not_configured", _mount),
    do: "The mount for #{name(service)} lacks a setting. Complete it in mcpd's config first."

  defp helps(service, "upstream_unavailable", _mount),
    do: "#{name(service)} did not answer. Ask again in a minute."

  defp helps(service, _code, _mount),
    do: "mcpd cannot read #{name(service)} right now. Ask again in a minute."

  # mcpd keeps a failure for a while, so a retry clears it first.
  defp warm(mount),
    do:
      "Unlock 1Password there, then run mcpd-ctl creds retry #{mount} && mcpd-ctl creds warm #{mount} in a terminal. If that does not help, see docs/new-machine.md in mcpd."

  defp name(service), do: String.capitalize(service)

  @doc """
  Whether mcpd has shown a mount of `service`. While it has not, asking looks again in the
  background, at most every ten minutes, or every minute while mcpd does not answer, and answers
  false until then.
  """
  @spec here?(String.t()) :: boolean()
  def here?(service) do
    {services, asked} = :persistent_term.get(key(), {MapSet.new(), nil})

    cond do
      service in services ->
        true

      Profiles.native?() or (asked != nil and now() - asked < @ask_again_seconds) ->
        false

      true ->
        :persistent_term.put(key(), {services, now()})
        {:ok, _pid} = Task.start(fn -> mounts() end)
        false
    end
  end

  defp remember(services) do
    case :persistent_term.get(key(), {MapSet.new(), nil}) do
      {^services, _asked} -> :ok
      _other -> :persistent_term.put(key(), {services, now()})
    end
  end

  defp now, do: System.monotonic_time(:second)
  defp key, do: {__MODULE__, Ontic.Env.async_owner()}
end
