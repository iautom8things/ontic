defmodule Ontic.Accounts.Devices do
  @moduledoc """
  The browsers, phones and apps that are signed in, and how one of them is signed out
  (ontic.access.req.device_list).

  Sign-in never waits for this list: what fails here is logged, and the browser stays signed in.

  A removal outlives a restored backup. The hashes of the removed tokens stand in a file beside the
  database for as long as a token lives, and `settle/0` deletes those tokens before Ontic serves
  its first page.
  """
  import Ecto.Query

  alias Ontic.Accounts.{Device, UserToken}
  alias Ontic.{Presence, Repo}
  alias Phoenix.Socket.Broadcast

  require Logger

  @file_name "removed-sign-ins.json"
  @topic "devices"
  @seen_every_s 3600
  @name_max 60

  @type row :: %{
          id: Ecto.UUID.t(),
          name: String.t(),
          last_seen_at: DateTime.t() | nil,
          open?: boolean()
        }

  ## The list

  @doc "Hears `:devices_changed` when a device came, went or got another name."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Ontic.PubSub, @topic)

  @doc """
  The devices with a token that still signs in, the last seen first, and how many tokens no browser
  used since Ontic started this list.
  """
  @spec list() :: {:ok, [row()], non_neg_integer()} | :error
  def list do
    guarded(:error, fn ->
      open = Presence.devices()

      devices =
        Repo.all(
          from d in Device,
            join: t in assoc(d, :tokens),
            where: t.inserted_at > ago(^UserToken.session_validity_in_days(), "day"),
            preload: [tokens: t]
        )

      rows = for device <- devices, do: row(device, open)
      {:ok, Enum.sort_by(rows, &{&1.open?, stamp(&1)}, :desc), Repo.aggregate(unused(), :count)}
    end)
  end

  defp row(device, open) do
    seen = for %{last_seen_at: %DateTime{} = at} <- device.tokens, do: at

    %{
      id: device.id,
      name: device.own_name || device.name,
      last_seen_at: Enum.max(seen, DateTime, fn -> nil end),
      open?: MapSet.member?(open, device.id)
    }
  end

  defp stamp(%{last_seen_at: nil}), do: 0
  defp stamp(%{last_seen_at: at}), do: DateTime.to_unix(at, :microsecond)

  # A sign-in gets its device with the next page, and a capture's token lives for seconds.
  defp unused do
    from t in UserToken,
      where: is_nil(t.device_id) and t.inserted_at < ago(1, "hour"),
      where: t.inserted_at > ago(^UserToken.session_validity_in_days(), "day")
  end

  ## A browser comes

  @doc """
  Notes that the browser with the user agent `agent` came with `token`, and answers its device.
  A token with none starts one. When it came is written once an hour.
  """
  @spec meet(UserToken.t(), String.t() | nil) :: Ecto.UUID.t() | nil
  def meet(%UserToken{device_id: nil} = token, agent) do
    guarded(nil, fn ->
      {:ok, id} = Repo.transaction(fn -> start(token, agent) end)
      changed()
      id
    end)
  end

  def meet(%UserToken{device_id: id} = token, _agent) do
    now = DateTime.utc_now()

    if token.last_seen_at == nil or DateTime.diff(now, token.last_seen_at) >= @seen_every_s do
      guarded(nil, fn ->
        Repo.update_all(from(t in UserToken, where: t.id == ^token.id), set: [last_seen_at: now])
      end)
    end

    id
  end

  # Two requests of a new browser can come together. The second one takes the device of the first.
  defp start(token, agent) do
    device = Repo.insert!(%Device{user_id: token.user_id, name: Device.name(agent)})
    free = from t in UserToken, where: t.id == ^token.id and is_nil(t.device_id)

    case Repo.update_all(free, set: [device_id: device.id, last_seen_at: DateTime.utc_now()]) do
      {1, _} ->
        device.id

      {0, _} ->
        Repo.delete!(device)
        Repo.one(from t in UserToken, where: t.id == ^token.id, select: t.device_id)
    end
  end

  ## What the owner does

  @doc "Calls the device `id` `name`, or what its browser says when `name` is empty."
  @spec rename(Ecto.UUID.t(), String.t()) :: :ok | :error
  def rename(id, name) do
    name = name |> String.trim() |> String.slice(0, @name_max)

    guarded(:error, fn ->
      set = [own_name: if(name != "", do: name)]
      {count, _} = Repo.update_all(from(d in Device, where: d.id == ^id), set: set)
      changed()
      if count == 1, do: :ok, else: :error
    end)
  end

  @doc "Signs the device `id` out and closes its open pages. No other device notices."
  @spec remove(Ecto.UUID.t()) :: :ok | :error
  def remove(id) do
    guarded(:error, fn ->
      delete(from t in UserToken, where: t.device_id == ^id)
      Repo.delete_all(from d in Device, where: d.id == ^id)
      close(id)
      changed()
      :ok
    end)
  end

  @doc "Ends the sign-ins that no browser used since Ontic started this list."
  @spec remove_unused() :: :ok | :error
  def remove_unused do
    guarded(:error, fn ->
      delete(unused())
      changed()
      :ok
    end)
  end

  @doc """
  Ends the sign-in with `token`, with the device it belongs to. It raises when the token stays, so
  nobody believes they signed out while it still works.
  """
  @spec sign_out(binary()) :: :ok
  def sign_out(token) do
    query = UserToken.by_token_query(token)
    device = Repo.one(from t in query, select: t.device_id)
    if device == nil or remove(device) == :error, do: delete(query)
    :ok
  end

  defp delete(query) do
    hashes = Repo.all(from t in query, select: t.token)
    Repo.delete_all(query)
    keep(hashes)
  end

  @doc "Whether the device `id` has a sign-in."
  @spec signed_in?(Ecto.UUID.t()) :: boolean()
  def signed_in?(id), do: Repo.exists?(from t in UserToken, where: t.device_id == ^id)

  @doc "The topic that says `disconnect` when the device `id` is signed out."
  @spec topic(Ecto.UUID.t()) :: String.t()
  def topic(id), do: "devices:" <> id

  # Each page connects again by itself, and is asked to sign in.
  defp close(id) do
    topic = topic(id)
    message = %Broadcast{topic: topic, event: "disconnect", payload: %{}}
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, message)
    Presence.close(id)
  end

  defp changed, do: Phoenix.PubSub.broadcast(Ontic.PubSub, @topic, :devices_changed)

  ## As Ontic starts

  @doc false
  def child_spec(_arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}

  @doc false
  def start_link do
    settle()
    :ignore
  end

  @doc """
  Hashes the tokens that an older release wrote, deletes the removed ones that a restored backup
  brought back, and forgets what no longer signs in. Nothing here can keep Ontic from starting.
  """
  @spec settle() :: :ok
  def settle do
    guarded(nil, fn ->
      for token <- Repo.all(from t in UserToken, where: not t.hashed) do
        set = [token: UserToken.hash(token.token), hashed: true]
        Repo.update_all(from(t in UserToken, where: t.id == ^token.id), set: set)
      end
    end)

    guarded(nil, fn ->
      case removed() do
        {:ok, removed} ->
          hashes = Map.keys(removed)
          Repo.delete_all(from t in UserToken, where: t.token in ^hashes)

        {:error, why} ->
          Logger.info("There is no list of removed devices to read: #{why}")
      end
    end)

    guarded(nil, fn ->
      days = UserToken.session_validity_in_days()
      Repo.delete_all(from t in UserToken, where: t.inserted_at < ago(^days, "day"))

      used = from t in UserToken, where: not is_nil(t.device_id), select: t.device_id
      Repo.delete_all(from d in Device, where: d.id not in subquery(used))
    end)

    :ok
  end

  ## The file of the removed ones

  defp keep([]), do: :ok

  defp keep(hashes) do
    now = DateTime.utc_now()

    :global.trans({__MODULE__, self()}, fn ->
      before = with {:ok, %{} = removed} <- removed(), do: removed, else: (_none -> %{})
      kept = Map.merge(before, Map.new(hashes, &{&1, now}))
      rows = for {hash, at} <- kept, do: %{hash: Base.encode64(hash), at: at}
      path = path()
      File.mkdir_p!(Path.dirname(path))
      File.write!(path <> ".new", Jason.encode!(rows))
      File.chmod!(path <> ".new", 0o600)
      File.rename!(path <> ".new", path)
    end)

    :ok
  rescue
    error -> told(error)
  end

  # By hash, when each was removed. One that no backup can bring back any more is left out.
  defp removed do
    since = DateTime.add(DateTime.utc_now(), -UserToken.session_validity_in_days(), :day)

    with {:ok, text} <- File.read(path()),
         {:ok, rows} when is_list(rows) <- Jason.decode(text) do
      {:ok,
       for %{"hash" => hash, "at" => at} <- rows,
           {:ok, hash} <- [Base.decode64(hash)],
           {:ok, at, 0} <- [DateTime.from_iso8601(at)],
           DateTime.after?(at, since),
           into: %{} do
         {hash, at}
       end}
    else
      {:error, why} when is_atom(why) -> {:error, why}
      _unreadable -> {:error, :unreadable}
    end
  end

  defp path, do: Path.join(Ontic.Paths.state_dir(), @file_name)

  # The words of an error can hold what it was about, so only its name is logged.
  defp guarded(failed, run) do
    run.()
  rescue
    error ->
      told(error)
      failed
  catch
    :exit, _why ->
      Logger.warning("The list of devices could not be read or written: the database is away")
      failed
  end

  defp told(%name{}),
    do: Logger.warning("The list of devices could not be read or written: #{inspect(name)}")
end
