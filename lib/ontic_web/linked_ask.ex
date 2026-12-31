defmodule OnticWeb.LinkedAsk do
  @moduledoc """
  A question of the owner's page to one linked machine, and its answer. `OnticWeb.LinkedSchedules`
  and `OnticWeb.LinkedSubscriptions` ask this way, each machine on its own.
  """
  alias Ontic.Fleet.{Answer, Peer, Protocol, Reach, Shown}
  alias Ontic.Instances

  @wait_ms to_timeout(second: 5)
  @long_ms to_timeout(second: 20)

  @typedoc """
  Why there is no answer: the machine is `:late` or `:offline`, it `refused` in words of its own, or
  a sentence on what went wrong with it.
  """
  @type why :: :late | :offline | {:refused, String.t()} | String.t()
  @type refusal :: {:error, why()}

  @doc """
  Every linked machine, with nil when it answers questions now, else why not. `what` names its
  rows in the sentence. `older?` says whether a machine is too old to send them. A page that
  changes something there asks `writers/1`.
  """
  @spec machines(String.t(), (map() -> boolean())) :: [{String.t(), String.t() | nil}]
  def machines(what, older? \\ &Protocol.too_old?/1) do
    for peer <- Shown.list(),
        peer.enabled or Instances.connects?(peer),
        peer.allowed_domains != [],
        do: {peer.name, silent(peer, what, older?)}
  end

  @doc "As `machines/1`, for a page that changes something there. One that is only read says so."
  @spec writers(String.t()) :: [{String.t(), String.t() | nil}]
  def writers(what), do: machines(what, &(not Protocol.takes_acts?(&1)))

  defp silent(%{enabled: false, name: name}, what, _older?),
    do: "This machine cannot connect to #{name}, so its #{what} are not shown."

  defp silent(%{status: :online, name: name} = peer, what, older?),
    do: if(older?.(peer), do: Reach.no_acts(name, older(name, what)))

  defp silent(%{name: name}, what, _older?), do: away(name, what)

  @doc "That the machine `name` needs an update before its `what` can come."
  @spec older(String.t(), String.t()) :: String.t()
  def older(name, what),
    do: "#{name} runs an older Ontic, so its #{what} are not shown. Update it there."

  @doc "That the machine `name` is away, and `what` is missing for it."
  @spec away(String.t(), String.t()) :: String.t()
  def away(name, what), do: "#{name} is out of reach, so its #{what} are not shown."

  @doc """
  Reads `path` of the machine `name`. With `wait: :long` that machine may ask a service for the
  answer, which can take seconds, and with `wait: ms` it gets that long.
  """
  @spec get(String.t(), String.t(), keyword(), keyword()) :: {:ok, map()} | refusal()
  def get(name, path, params \\ [], opts \\ []),
    do: ask(name, &Req.get/2, [url: path, params: params] ++ wait(opts))

  @doc "Sends `body` to `path` of the machine `name`, once. `opts` are those of `get/4`."
  @spec post(String.t(), String.t(), map(), keyword()) :: {:ok, map()} | refusal()
  def post(name, path, body, opts \\ []),
    do: ask(name, &Req.post/2, [url: path, json: body] ++ wait(opts))

  defp wait(wait: :long), do: [receive_timeout: @long_ms]
  defp wait(wait: ms) when is_integer(ms), do: [receive_timeout: ms]
  defp wait([]), do: [receive_timeout: @wait_ms]

  defp ask(name, method, opts) do
    case Peer.rpc(name) do
      {:ok, req} ->
        req |> method.([redirect: false] ++ opts) |> reply()

      _offline ->
        {:error, :offline}
    end
  end

  defp reply({:ok, %Req.Response{status: status, body: body} = response}) do
    case {status, decoded(body)} do
      {200, %{} = body} ->
        {:ok, body}

      {status, %{"error" => why}} when is_binary(why) and status < 500 ->
        {:error, {:refused, Answer.named(why, elem(Answer.from(response), 0))}}

      {status, _none} when status >= 500 ->
        {:error, Answer.words(response)}

      {status, _none} when status in [401, 403, 404] ->
        {:error, {:refused, "It did not allow this."}}

      _other ->
        {:error, "It answered in a way Ontic could not read."}
    end
  end

  defp reply({:error, %{reason: :timeout}}), do: {:error, :late}
  defp reply({:error, _dropped}), do: {:error, :offline}

  defp decoded(%{} = body), do: body

  defp decoded(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      {:error, _why} -> nil
    end
  end

  @doc "The refusal of a read as a sentence. `what` is missing without it."
  @spec unread(String.t(), why(), String.t()) :: String.t()
  def unread(_name, {:refused, why}, _what), do: why
  def unread(_name, why, _what) when is_binary(why), do: why
  def unread(name, :late, _what), do: "#{name} did not answer in time."
  def unread(name, :offline, what), do: away(name, what)

  @doc "The refusal of a tap as a sentence. After a late answer nobody knows if it was done."
  @spec undone(String.t(), why()) :: String.t()
  def undone(_name, {:refused, why}), do: why
  def undone(_name, why) when is_binary(why), do: why

  def undone(name, :late),
    do: "#{name} did not answer. Look at the row before you try again."

  def undone(name, :offline), do: "#{name} is out of reach right now."

  @doc """
  `struct` with the `fields` of a row that another machine sent. What this Ontic does not know, such
  as a status of a newer one, stays out.
  """
  @spec struct_of(struct(), map(), [atom()]) :: struct()
  def struct_of(struct, json, fields),
    do: struct |> Ecto.Changeset.cast(json, fields) |> Ecto.Changeset.apply_changes()
end
