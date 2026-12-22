defmodule Ontic.Bw.Bridge do
  @moduledoc """
  Import tracker issues into a listed board. Only titles sync. The owner can
  approve a link with set_outbound(:owner, link.id, true), revoke with false,
  or unlink(:owner, link.id) to stop both directions without deleting either issue.
  A simultaneous edit waits for a human to make the titles match.
  """
  import Ecto.Query, only: [from: 2, dynamic: 2]
  alias Ontic.Bw
  alias Ontic.Bw.{BridgeMapping, Identity, TicketKey}
  alias Ontic.Bw.Bridge.{GitHubIssues, Intent, Linear, Link}
  alias Ontic.Repo

  @type item :: %{id: String.t(), title: String.t()}
  @callback pull(map(), term()) :: {:ok, [map()], term()} | {:error, term()}
  @callback normalize(map()) :: item() | {:error, :wrong_issue | :malformed}
  @callback plan(String.t(), String.t(), String.t()) :: :equal | :import | :export | :conflict
  @callback apply(map(), item()) :: {:ok, item()} | {:error, term()}
  @callback lookup(map(), String.t()) :: {:ok, item()} | {:error, term()}

  def plan(_, same, same), do: :equal
  def plan(base, base, _), do: :import
  def plan(base, _, base), do: :export
  def plan(_, _, _), do: :conflict

  def links(board) do
    case board_id(%{board: board, domain: Bw.Boards.domain(board)}) do
      {:ok, uuid} -> Link.active(uuid)
      {:error, _} -> []
    end
  end

  def set_outbound(:owner, id, enabled) when is_boolean(enabled) do
    change_link(id, fn link ->
      if link.unlinked or is_nil(link.mapping_id),
        do: {:error, :unlinked},
        else: save(link, approved: enabled)
    end)
  end

  def set_outbound(_, _, _), do: {:error, :owner_required}

  def unlink(:owner, id) do
    change_link(id, fn link ->
      Repo.delete_all(from i in Intent, where: i.link_id == ^id)
      save(link, unlinked: true, approved: false)
    end)
  end

  def unlink(_, _), do: {:error, :owner_required}

  defp change_link(id, fun) do
    Repo.transaction(fn ->
      link = Repo.one!(from l in Link, where: l.id == ^id, lock: "FOR UPDATE")

      case fun.(link) do
        {:error, reason} -> Repo.rollback(reason)
        result -> result
      end
    end)
  end

  def poll(%{adapter: adapter, scope: scope} = config)
      when adapter in [GitHubIssues, Linear] do
    with :ok <- validate_scope(adapter, scope),
         {:ok, uuid} <- board_id(config) do
      tracker = tracker(adapter, scope)
      key = {__MODULE__, uuid, tracker}

      case Registry.register(Bw.BoardRegistry, key, nil) do
        {:ok, _} ->
          try do
            pages(Map.merge(config, %{uuid: uuid, tracker: tracker}), nil, MapSet.new())
          after
            Registry.unregister(Bw.BoardRegistry, key)
          end

        {:error, _} ->
          {:error, :busy}
      end
    end
  end

  defp board_id(%{board: "/" <> _ = board, domain: domain}) when domain in [:personal, :work] do
    cond do
      not Bw.listed?(board, {:agent, domain}) -> {:error, :unlisted_board}
      Bw.Boards.domain(board) != domain -> {:error, :wrong_domain}
      true -> identity_in_domain(board, domain)
    end
  end

  defp board_id(_), do: {:error, :invalid_board}

  defp identity_in_domain(board, domain) do
    with {:ok, identity} <- Identity.identify(board) do
      uuid = Identity.ensure!(identity).id

      conflicting_path? =
        Enum.any?(Bw.Boards.entries(), fn entry ->
          entry.domain != domain and Identity.common_dir(entry.path) == identity.common_dir
        end)

      prior_domain =
        from l in Link, where: l.board_uuid == ^uuid and l.domain != ^domain and not l.unlinked

      if conflicting_path? or Repo.exists?(prior_domain),
        do: {:error, :wrong_domain},
        else: {:ok, uuid}
    end
  end

  defp validate_scope(GitHubIssues, scope), do: GitHubIssues.validate_scope(scope)
  defp validate_scope(Linear, scope) when is_binary(scope) and scope != "", do: :ok
  defp validate_scope(_, _), do: {:error, :invalid_scope}

  defp tracker(GitHubIssues, scope), do: "github:" <> String.downcase(scope)
  defp tracker(Linear, scope), do: "linear:" <> scope

  defp pages(config, cursor, seen) do
    with {:ok, rows, next} <- config.adapter.pull(config, cursor),
         :ok <- Enum.reduce_while(rows, :ok, &poll_row(config, &1, &2)) do
      cond do
        is_nil(next) -> :ok
        MapSet.member?(seen, next) -> {:error, :invalid_cursor}
        true -> pages(config, next, MapSet.put(seen, next))
      end
    end
  end

  defp poll_row(config, row, :ok) do
    result = with %{id: _} = item <- config.adapter.normalize(row), do: sync(config, item)

    case result do
      {:error, reason} = error
      when reason in [
             :revoked,
             :rate_limited,
             :offline,
             :changed_board,
             :wrong_domain,
             :unlisted_board
           ] ->
        {:halt, error}

      {:error, {:http, status}} = error when status >= 500 ->
        {:halt, error}

      _ ->
        {:cont, :ok}
    end
  end

  # bw rejects a leading dash even after "--". Never let an invalid title
  # block later issues. The next poll sees any correction on the tracker.
  defp sync(config, item) do
    if Bw.importable_title?(item.title), do: sync_issue(config, item), else: :skip
  end

  defp sync_issue(config, item) do
    key = [board_uuid: config.uuid, tracker: config.tracker, external_id: item.id]

    case Repo.get_by(Link, key) do
      nil ->
        import_issue(
          config,
          item,
          struct!(Link, key ++ [domain: config.domain, baseline: item.title])
        )

      %{unlinked: true} ->
        :skip

      %{domain: domain} when domain != config.domain ->
        {:error, :wrong_domain}

      %{mapping_id: nil} = link ->
        import_issue(config, item, link)

      link ->
        reconcile(config, item, link)
    end
  end

  defp clean?(title), do: Ontic.Secrets.screen(title) == :clean

  defp import_issue(config, item, link) do
    with true <- clean?(item.title), :ok <- current(config) do
      case matching_mappings(link) do
        [] when is_nil(link.id) ->
          create_ticket(config, Repo.insert!(link))

        [] ->
          recover_import(config, link, item)

        [id] ->
          link
          |> Ecto.Changeset.change(mapping_id: id, approved: false, baseline: item.title)
          |> Repo.insert_or_update!()

        _ ->
          {:error, :ambiguous_import}
      end
    end
  end

  # Earlier GitHub mappings stored the repository in the issue ID.
  defp matching_mappings(link) do
    match = dynamic([m], m.tracker == ^link.tracker and m.external_id == ^link.external_id)

    match =
      case link.tracker do
        "github:" <> repo ->
          qualified = repo <> "#" <> link.external_id

          dynamic(
            [m],
            ^match or
              (m.tracker == "github" and fragment("lower(?)", m.external_id) == ^qualified)
          )

        _ ->
          match
      end

    Repo.all(
      from m in BridgeMapping,
        join: k in TicketKey,
        on: k.id == m.ticket_key_id,
        where: k.board_uuid == ^link.board_uuid,
        where: ^match,
        limit: 2,
        select: m.id
    )
  end

  # A bw commit can survive a crash before its database mapping commits.
  defp recover_import(config, link, item) do
    with {:ok, tickets} <-
           Bw.list({:system, :bridge}, config.board, %{all: true, links: false, grep: link.id}) do
      case Enum.filter(tickets, &String.contains?(&1["description"] || "", marker(link))) do
        [] -> create_ticket(config, save(link, baseline: item.title))
        [ticket] -> attach(config, link, ticket)
        _ -> {:error, :ambiguous_import}
      end
    end
  end

  defp marker(link), do: "Ontic link #{link.id}"

  defp create_ticket(config, link) do
    attrs = %{
      title: link.baseline,
      description: "#{link.tracker} ##{link.external_id}\n\n#{marker(link)}"
    }

    with {:ok, ticket} <- Bw.create({:system, :bridge}, config.board, attrs, links: false),
         do: attach(config, link, ticket)
  end

  defp attach(config, link, %{"id" => id}) do
    key = TicketKey.claim!(config.board, id, true)

    if key.board_uuid == link.board_uuid do
      Repo.transaction(fn ->
        {:ok, mapping} = BridgeMapping.link(key, link.tracker, link.external_id)
        save(link, mapping_id: mapping.id)
      end)
    else
      {:error, :changed_board}
    end
  end

  defp current(config) do
    case board_id(config) do
      {:ok, uuid} when uuid == config.uuid -> :ok
      _ -> {:error, :changed_board}
    end
  end

  defp reconcile(config, item, link) do
    mapping = Repo.get!(BridgeMapping, link.mapping_id)
    key = Repo.get!(TicketKey, mapping.ticket_key_id)

    with :ok <- current(config),
         {:ok, %{"title" => local}} <-
           Bw.show({:system, :bridge}, config.board, key.ticket_id, links: false) do
      case Intent.pending(link.id) do
        nil -> decide(config, link, item, key.ticket_id, local)
        intent -> handle_write(link, resolve(config, link, intent, local))
      end
    end
  end

  defp decide(config, link, item, ticket, local) do
    case config.adapter.plan(link.baseline, local, item.title) do
      :equal when local != link.baseline ->
        if clean?(local), do: save(link, baseline: local)

      :import ->
        with true <- clean?(item.title),
             {:ok, %{title: title}} when title == item.title <-
               config.adapter.lookup(config, item.id),
             :ok <- current(config),
             %{unlinked: false} <- Repo.get!(Link, link.id),
             {:ok, _} <- Bw.import_title(config.board, ticket, local, item.title),
             do: save(link, baseline: item.title)

      :export when link.approved ->
        with true <- clean?(local),
             {:ok, %{title: remote}} when remote == link.baseline <-
               config.adapter.lookup(config, item.id),
             {:ok, %Intent{} = intent} <-
               change_link(link.id, fn fresh ->
                 if fresh.approved and not fresh.unlinked,
                   do: Repo.insert!(%Intent{link_id: link.id, title: local}),
                   else: :skip
               end) do
          handle_write(link, send_title(config, link, intent))
        end

      _ ->
        :skip
    end
  end

  # A permanent rejection needs fresh owner approval. Transport failures
  # leave the intent in place for lookup on the next poll.
  defp handle_write(link, {:error, {:http, status}})
       when status in 400..499 and status not in [408, 409, 425, 429], do: quarantine(link)

  defp handle_write(link, {:error, reason}) when reason in [:rejected, :wrong_issue],
    do: quarantine(link)

  defp handle_write(_, result), do: result

  defp quarantine(link) do
    change_link(link.id, fn fresh ->
      Repo.delete_all(from i in Intent, where: i.link_id == ^link.id)
      save(fresh, approved: false)
    end)
  end

  defp send_title(config, link, intent) do
    with :ok <- current(config),
         %{approved: true, unlinked: false} <- Repo.get!(Link, link.id),
         {:ok, %{title: title}} when title == intent.title <-
           config.adapter.apply(config, %{id: link.external_id, title: intent.title}) do
      confirm(link, intent, title)
    end
  end

  defp resolve(config, link, intent, local) do
    with {:ok, item} <- config.adapter.lookup(config, link.external_id) do
      cond do
        item.title in [intent.title, local] ->
          if clean?(item.title), do: confirm(link, intent, item.title)

        item.title != link.baseline ->
          :conflict

        local != intent.title or not link.approved ->
          change_link(link.id, fn _ ->
            Repo.delete_all(from i in Intent, where: i.id == ^intent.id)
          end)

        true ->
          if clean?(intent.title), do: send_title(config, link, intent)
      end
    end
  end

  defp confirm(link, intent, title) do
    change_link(link.id, fn fresh ->
      unless fresh.unlinked do
        Repo.delete!(intent)
        save(fresh, baseline: title)
      end
    end)
  end

  defp save(link, attrs), do: link |> Ecto.Changeset.change(attrs) |> Repo.update!()
end
