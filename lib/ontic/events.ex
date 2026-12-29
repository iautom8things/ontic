defmodule Ontic.Events do
  @moduledoc """
  Subscriptions to events of other services (ontic.events). A chat, thread or worker says what
  it wants to hear of a source. Ontic reads the source, however many want it, and keeps which
  event each of them wanted.

  With no subscription nothing runs: no process, no timer and no job (`Ontic.Jobs.EventPoll`).
  The adapters are `providers` of `config :ontic, Ontic.Events`, name to module.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Secrets, ThreadGroups, Threads, Watches}
  alias Ontic.Events.{Filter, Match, Record, Source, Subscription}
  alias Ontic.Jobs.EventPoll
  alias Ontic.Sessions.Session

  @open [:starting, :active]
  @lock "ontic_events"
  @keep_days 7
  @text_bytes 1_500
  @name_bytes 200

  ## Subscribe

  @doc """
  Subscribes `session`'s chat, thread or worker to a source. `args` holds provider, workspace,
  login and filter, with string keys. The same wish again answers the subscription there is.
  Nothing that happened before counts.
  """
  @spec subscribe(Session.t(), map()) :: {:ok, Subscription.t()} | {:error, String.t()}
  def subscribe(%Session{} = session, args) do
    with {:ok, target} <- Watches.target(session),
         :ok <- reachable(target),
         domain = domain(target),
         {:ok, name, provider} <- provider(args["provider"]),
         {:ok, account} <- account(provider, domain, args),
         {:ok, filter} <- Filter.new(args["filter"] || %{}, provider.fields()) do
      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)
        source = source!(name, account, domain)
        same(source, target, filter) || start!(source, target, filter, session)
      end)
    end
  end

  defp reachable(target) do
    if reason = gone(target),
      do: {:error, "No event can reach you: #{Watches.why(reason)}."},
      else: :ok
  end

  defp provider(name) do
    case providers() do
      %{^name => module} ->
        {:ok, name, module}

      none when none == %{} ->
        {:error, "This Ontic has no source of events yet."}

      known ->
        {:error, "There is no source #{inspect(name)}. There is #{names(Map.keys(known))}."}
    end
  end

  defp providers, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :providers, %{})

  # With one login the caller need not name it.
  defp account(provider, domain, args) do
    accounts = provider.accounts(domain)

    fits =
      for account <- accounts,
          args["workspace"] in [nil, account.workspace],
          args["login"] in [nil, account.login],
          do: account

    case fits do
      [account] -> {:ok, account}
      _none_or_many when accounts == [] -> {:error, "This source has no #{domain} login here."}
      _none_or_many -> {:error, "Name one workspace and login: #{names(accounts)}."}
    end
  end

  defp names(list) do
    Enum.map_join(list, ", ", fn
      %{workspace: workspace, login: login} -> "#{workspace} / #{login}"
      name -> name
    end)
  end

  defp source!(name, account, domain) do
    key = [provider: name, workspace: account.workspace, login: account.login, domain: domain]
    Repo.get_by(Source, key) || Repo.insert!(struct!(Source, key))
  end

  defp same(source, {type, id}, filter) do
    from(s in Subscription,
      where:
        s.source_id == ^source.id and s.status in ^@open and s.target_type == ^type and
          s.target_id == ^id
    )
    |> Repo.all()
    |> Enum.find(&(&1.filter == filter))
  end

  defp start!(source, {type, id}, filter, session) do
    subscription =
      Repo.insert!(%Subscription{
        source_id: source.id,
        target_type: type,
        target_id: id,
        created_by_session_id: session.id,
        filter: filter
      })

    :ok = EventPoll.now(source.id)
    subscription
  end

  ## End

  @doc "Ends subscription `id` of `target`. One that has ended keeps its reason."
  @spec unsubscribe(Watches.target(), String.t()) ::
          {:ok, Subscription.t()} | {:error, String.t()}
  def unsubscribe({type, target_id}, id) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %Subscription{} = subscription <-
           Repo.get_by(Subscription, id: id, target_type: type, target_id: target_id) do
      finish([subscription], :unsubscribed)
      {:ok, Repo.reload!(subscription)}
    else
      _none -> {:error, "You have no such subscription."}
    end
  end

  @doc "Ends every subscription of `target` with `reason`."
  @spec end_for_target(Watches.target(), atom() | String.t()) :: :ok
  def end_for_target({type, id}, reason) do
    from(s in Subscription,
      where: s.status in ^@open and s.target_type == ^type and s.target_id == ^id
    )
    |> Repo.all()
    |> finish(reason)
  end

  defp finish([], _reason), do: :ok

  defp finish(subscriptions, reason) do
    ids = Enum.map(subscriptions, & &1.id)
    now = DateTime.utc_now()

    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.advisory_lock!(@lock)

        Repo.update_all(from(s in Subscription, where: s.id in ^ids and s.status in ^@open),
          set: [status: :ended, end_reason: to_string(reason), ended_at: now, updated_at: now]
        )

        for id <- subscriptions |> Enum.map(& &1.source_id) |> Enum.uniq(),
            not wanted?(id),
            do: EventPoll.stop(id)

        :ok
      end)

    :ok
  end

  ## Read

  @doc "Whether somebody subscribes to source `id`."
  @spec wanted?(String.t()) :: boolean()
  def wanted?(id), do: Repo.exists?(open(id))

  @doc """
  Reads source `id` to its end and keeps what is new. `:busy` says that another read of it
  runs or moved the cursor, and nothing of this page was kept. The lock belongs to the process,
  so one that dies leaves none behind, and the next read goes on from the last page that was
  saved.
  """
  @spec read(String.t()) :: :ok | :busy | {:error, String.t()}
  def read(id) do
    lock = {{__MODULE__, id}, self()}

    case :global.trans(lock, fn -> read_locked(Repo.get(Source, id)) end, [node()], 0) do
      :aborted -> :busy
      answer -> answer
    end
  end

  defp read_locked(nil), do: :ok

  # Those that start now have heard nothing until the last page of this read is saved.
  defp read_locked(source) do
    starting = for s <- fit(source), s.status == :starting, do: s.id
    pages(source, starting)
  end

  defp pages(source, starting) do
    with [_ | _] = subscriptions <- fit(source),
         {:ok, _name, provider} <- provider(source.provider),
         wanted = subscriptions |> Enum.map(& &1.filter) |> Enum.uniq(),
         account = Map.take(source, [:workspace, :login]),
         {:ok, page} <- provider.read(account, wanted, source.cursor),
         {:ok, source} <- save(source, page, if(page.more?, do: [], else: starting)) do
      if page.more?, do: pages(source, starting), else: :ok
    else
      [] -> :ok
      {:error, :moved} -> :busy
      {:error, reason} -> failed(source, reason)
    end
  end

  defp failed(source, reason) do
    Repo.update_all(from(s in Source, where: s.id == ^source.id), set: [error: clip(reason, 500)])
    {:error, reason}
  end

  # The subscriptions that still may hear this source. A thread can move to a project of the
  # other domain, and a target can be gone: both end here, with the reason.
  defp fit(source) do
    Enum.filter(Repo.all(open(source.id)), fn subscription ->
      target = {subscription.target_type, subscription.target_id}

      case gone(target) || if(domain(target) != source.domain, do: :domain_changed) do
        nil ->
          true

        reason ->
          finish([subscription], reason)
          false
      end
    end)
  end

  # The screening runs a program, so it comes before the transaction.
  defp save(source, page, started) do
    active = for s <- fit(source), s.status == :active, do: s

    found =
      for event <- unseen(source, page.events) do
        readers = for s <- active, Filter.match?(s.filter, event), do: s.id
        {record(source, event, readers != []), readers}
      end

    Repo.transaction(fn ->
      source = move!(source, page.cursor)
      insert!(found)

      Repo.update_all(from(s in Subscription, where: s.id in ^started and s.status == :starting),
        set: [status: :active, updated_at: DateTime.utc_now()]
      )

      source
    end)
  end

  defp unseen(source, events) do
    events = Enum.uniq_by(events, & &1.key)
    keys = Enum.map(events, & &1.key)

    seen =
      from(r in Record, where: r.source_id == ^source.id and r.key in ^keys, select: r.key)
      |> Repo.all()
      |> MapSet.new()

    Enum.reject(events, &(&1.key in seen))
  end

  # Only the read that started from this cursor moves it.
  defp move!(%Source{id: id, version: version} = source, cursor) do
    now = DateTime.utc_now()
    next = [cursor: cursor, version: version + 1, read_at: now, error: nil, updated_at: now]

    case Repo.update_all(from(s in Source, where: s.id == ^id and s.version == ^version),
           set: next
         ) do
      {1, _} -> struct!(source, next)
      {0, _} -> Repo.rollback(:moved)
    end
  end

  defp insert!([]), do: :ok

  defp insert!(found) do
    now = DateTime.utc_now()
    old = DateTime.add(now, -@keep_days, :day)
    Repo.delete_all(from r in Record, where: r.inserted_at < ^old)
    Repo.insert_all(Record, Enum.map(found, &elem(&1, 0)))

    matches =
      for {record, readers} <- found, reader <- still_active(readers) do
        %{id: id(), subscription_id: reader, record_id: record.id, inserted_at: now}
      end

    Repo.insert_all(Match, matches)
    :ok
  end

  defp still_active([]), do: []

  defp still_active(ids),
    do:
      Repo.all(from s in Subscription, where: s.id in ^ids and s.status == :active, select: s.id)

  @blank Map.new(~w(kind resource subject actor text url)a, &{&1, nil})

  defp record(source, event, wanted?) do
    kept = if wanted?, do: kept(event), else: @blank
    base = %{id: id(), source_id: source.id, key: event.key, at: event.at}
    base |> Map.put(:inserted_at, DateTime.utc_now()) |> Map.merge(kept)
  end

  # Words from outside: secrets are taken out before the text is cut, so half of one never
  # stays, and what cannot be screened is left out.
  defp kept(event) do
    names = Map.new(~w(resource subject actor url)a, &{&1, clip(event[&1], @name_bytes)})

    if Secrets.screen(Enum.map_join(names, "\n", fn {_field, name} -> name || "" end)) == :clean do
      names
    else
      Map.merge(names, %{actor: nil, url: nil})
    end
    |> Map.merge(%{kind: event.kind, text: screened(event[:text])})
  end

  defp screened(nil), do: nil

  defp screened(text) do
    case Secrets.screen(text) do
      :clean -> clip(text, @text_bytes)
      {:found, findings} -> text |> Secrets.redact(findings) |> clip(@text_bytes)
      {:error, _reason} -> nil
    end
  end

  defp clip(nil, _bytes), do: nil
  defp clip(text, bytes) when byte_size(text) <= bytes, do: text
  defp clip(text, bytes), do: String.byte_slice(text, 0, bytes)

  defp open(source_id),
    do: from(s in Subscription, where: s.source_id == ^source_id and s.status in ^@open)

  defp gone({type, id}), do: Watches.gone(%Watches.Watch{target_type: type, target_id: id})

  # Where the target belongs now: its project's domain, and a thread's without one its login's.
  defp domain({:thread, id}), do: id |> Threads.get() |> Threads.domain()
  defp domain(target), do: ThreadGroups.domain(target) || :work

  defp id, do: Ecto.UUID.generate(version: 7)
end
