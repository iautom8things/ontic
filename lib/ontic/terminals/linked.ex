defmodule Ontic.Terminals.Linked do
  @moduledoc """
  The terminals of a thread on a linked machine (ontic.terminals.linked), as the page here asks for
  them. `OnticWeb.Peer.TerminalsController` answers there, and `OnticWeb.LinkedTerminalSocket`
  carries the screen of one.

  Each answer that is a no has its reason:

    * `:offline` - that machine is away
    * `:one_way` - it is there and only connects to this one, so no screen gets through
    * `:updating` - its Ontic is older than this
    * `:not_allowed` - the owner has not allowed terminals there for this link, or the link does not
      have the thread
    * `:no_such_terminal` - the terminal is gone
    * `:full` and `:unavailable` - as `Ontic.Terminals.create/3` says there
    * `:no_folder` - the folder of the thread is not ready, or gone
    * `:no_app` - as `Ontic.Terminals.open_native/1` says there
    * `{:refused, words}` - anything else, in words for a person
  """
  alias Ontic.Fleet.{Answer, Dial, Peer, Protocol, Store}
  alias Ontic.Terminals
  alias Ontic.Terminals.{Hub, Terminal}

  @reasons ~w(not_allowed no_such_terminal full unavailable no_folder no_app)a
  @words Map.new(@reasons, &{to_string(&1), &1})
  # What a page shows of a terminal. The ref of its backend stays on its machine.
  @fields ~w(id domain backend origin access tainted_after_auth title cwd last_command
             last_exit_code closed_at inserted_at)a
  # Rex can wait 5 seconds for each app.
  @wait_ms to_timeout(second: 20)

  @type reason ::
          :offline
          | :one_way
          | :updating
          | :not_allowed
          | :no_such_terminal
          | :full
          | :unavailable
          | :no_folder
          | :no_app
          | {:refused, String.t()}

  @doc "Whether the code of a message can run there at once, and its end is told."
  @spec runs?(String.t()) :: boolean()
  def runs?(instance), do: Protocol.knows?(Store.get(instance), :terminal_run)

  @doc "Whether the terminals of `instance` can be reached, before anything is asked."
  @spec way(String.t()) :: :ok | {:error, :offline | :one_way | :updating}
  def way(instance) do
    case Dial.way(instance) do
      :open ->
        if Protocol.knows?(Store.get(instance), :terminals), do: :ok, else: {:error, :updating}

      closed ->
        {:error, closed}
    end
  end

  @doc "What `Ontic.Terminals.shown/1` has for the thread there."
  @spec shown(String.t(), String.t()) :: {:ok, [Terminal.t()]} | {:error, reason()}
  def shown(instance, slug) do
    with {:ok, %{"terminals" => all}} <- ask(instance, :get, path(slug), []),
         do: {:ok, Enum.map(all, &read/1)}
  end

  @doc """
  Opens a terminal in the folder of the thread there. `again` is the id of an ended one that it
  takes the place, title and folder of. An older Ontic there passes over the `size`.
  """
  @spec create(String.t(), String.t(), String.t() | nil, Ontic.Terminals.Backend.size() | nil) ::
          {:ok, Terminal.t()} | {:error, reason()}
  def create(instance, slug, again \\ nil, size \\ nil) do
    asked = Map.merge(%{again: again}, sized(size))

    with {:ok, %{"terminal" => one}} <- ask(instance, :post, path(slug), json: asked),
         do: {:ok, read(one)}
  end

  @doc """
  Sends the code of a message to a terminal of the thread there, the one `at` if it is the owner's.
  With `now` it runs at once where that machine lets it, else it waits until they run it. It
  answers which terminal that is, the `run` that the thread's stream names when it ended, and
  whether it `ran?`. Before the step `:terminal_run` it only waits, and has no `run`.
  """
  @spec code(String.t(), String.t(), %{
          text: String.t(),
          lang: String.t(),
          at: String.t() | nil,
          now: boolean(),
          size: Ontic.Terminals.Backend.size() | nil
        }) ::
          {:ok, %{terminal: Terminal.t(), run: String.t() | nil, ran?: boolean()}}
          | {:error, reason()}
  def code(instance, slug, %{text: _, lang: _, at: _, now: _} = code) do
    {size, code} = Map.pop(code, :size)

    with :ok <- way(instance),
         {:knows, true} <- {:knows, Protocol.knows?(Store.get(instance), :terminal_code)},
         {:ok, %{"terminal" => one} = sent} <-
           ask(instance, :post, path(slug) <> "/code", json: Map.merge(code, sized(size))) do
      {:ok, %{terminal: read(one), run: sent["run"], ran?: sent["ran"] == true}}
    else
      {:knows, false} ->
        {:error, {:refused, "Update #{instance} to paste code in its terminals."}}

      no ->
        no
    end
  end

  defp sized({cols, rows}), do: %{cols: cols, rows: rows}
  defp sized(nil), do: %{}

  @doc "Ends a terminal there, or takes an ended one out of the list."
  @spec close(String.t(), String.t(), String.t()) :: :ok | {:error, reason()}
  def close(instance, slug, id), do: act(instance, slug, id, "close", %{})

  @doc "Lets the agents there read a terminal, or takes that back."
  @spec share(String.t(), String.t(), String.t(), :private | :read) :: :ok | {:error, reason()}
  def share(instance, slug, id, access),
    do: act(instance, slug, id, "share", %{access: access})

  @doc "Shows a terminal there in the app of its backend, which can be on this machine."
  @spec open_native(String.t(), String.t(), String.t()) :: :ok | {:error, reason()}
  def open_native(instance, slug, id), do: act(instance, slug, id, "open_native", %{})

  @doc "Where the WebSocket of a terminal is on its machine."
  @spec socket_path(String.t(), String.t()) :: String.t()
  def socket_path(slug, id), do: path(slug) <> "/" <> encoded(id) <> "/ws"

  @doc "What a page of another machine gets of a terminal here."
  @spec wire(Terminal.t()) :: map()
  def wire(%Terminal{} = terminal), do: Map.take(terminal, @fields)

  @doc """
  What the stream of the conversation `key` here tells a page elsewhere of its terminals: the ids of those the list
  has, and the commands that wait for the owner (`Ontic.Terminals.Hub.waits/1`).
  """
  @spec news(Terminals.key()) :: %{open: [Ecto.UUID.t()], waits: [map()]}
  def news(key) do
    shown = Terminals.shown(key)
    read = for %{closed_at: nil} = one <- shown, do: {one, Hub.around(one.id)}
    %{open: Enum.map(shown, & &1.id), waits: Hub.waits(read)}
  end

  @doc "The reasons that a machine sends as a word."
  def reasons, do: @reasons

  defp act(instance, slug, id, act, body) do
    with {:ok, _done} <- ask(instance, :post, "#{path(slug)}/#{encoded(id)}/#{act}", json: body),
         do: :ok
  end

  defp ask(instance, method, url, body) do
    with :ok <- way(instance), {:ok, req} <- Peer.rpc(instance) do
      req
      |> Req.request([method: method, url: url, receive_timeout: @wait_ms] ++ body)
      |> answer()
    end
  end

  defp answer({:ok, %Req.Response{status: status} = response}) do
    body = body(response.body)

    cond do
      status == 200 -> {:ok, body}
      reason = @words[body["reason"]] -> {:error, reason}
      Answer.meaning(status) == :offline -> {:error, :offline}
      # The link itself, or a thread that it does not have.
      status in [401, 403] -> {:error, :not_allowed}
      status == 404 -> {:error, :no_such_terminal}
      true -> {:error, {:refused, body["error"] || Answer.words(response)}}
    end
  end

  defp answer({:error, %{reason: :timeout}}),
    do: {:error, {:refused, "That machine did not answer in time."}}

  defp answer({:error, _down}), do: {:error, :offline}

  # A request to a peer leaves the body as it came.
  defp body(json) do
    case Jason.decode(json) do
      {:ok, %{} = body} -> body
      _other -> %{}
    end
  end

  defp read(sent), do: Ecto.embedded_load(Terminal, sent, :json)

  defp path(slug), do: "/peer/v1/operator/threads/#{encoded(slug)}/terminals"
  defp encoded(part), do: URI.encode(part, &URI.char_unreserved?/1)
end
