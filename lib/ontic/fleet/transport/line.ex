defmodule Ontic.Fleet.Transport.Line do
  @moduledoc """
  The channel to a machine that this one cannot open a connection to: the event stream which
  that machine holds open here (ontic.platform.line_requests). A request goes out as an event on
  the stream, with an id. That machine runs it through its own agent endpoint
  (`Ontic.Fleet.LineRequest`) and sends the answer in numbered pieces to
  `POST /peer/v1/line/:id`, which hands them to the process that asked. So a live thread works
  as well as a short read, and the callers of `Ontic.Fleet.Peer.rpc/1` notice nothing.

  Only the routes of `OnticWeb.Peer.LineRoutes` go out, and only to an Ontic that named their
  group. When the stream ends first, a read fails as a connection that closed. An act is asked
  for once more with the same id when that machine is back within seconds. It does each id once
  and answers what it did (`Ontic.Fleet.Once`), so nobody has to guess.
  """
  @behaviour Ontic.Fleet.Transport

  alias Ontic.Fleet.{Line, Transport}
  alias OnticWeb.Peer.LineRoutes

  @registry Ontic.Runtime.Registry
  @forwarded ~w(accept if-none-match content-type x-ontic-serves)
  # An answer takes the way through the other machine's stream first, so a call may take longer
  # than over a tunnel. A live thread sends a heartbeat every 15 seconds.
  @receive_ms %{rpc: to_timeout(second: 5), stream: to_timeout(second: 45)}
  # An answer that is read as a whole. A stream has no end to measure.
  @max_whole 32 * 1024 * 1024
  # As much as the agent endpoint reads of a body.
  @max_body 8_000_000
  # How long an act waits for its machine to come back, looking every @look_ms.
  @back_ms to_timeout(second: 10)
  @look_ms 200

  @impl Transport
  def open(%{name: name}, _gen) do
    if Line.answers?(name, "reads"),
      do: {:ok, %{name: name}},
      else: {:error, :offline, "#{name} is not connected to this machine now."}
  end

  @impl Transport
  def close(_handle), do: :ok

  # This module is Req's adapter, and the host of the address says which machine is meant.
  # `plug` is off, since it would take the adapter's place.
  @impl Transport
  def req_options(%{name: name}, kind) do
    [
      base_url: "http://" <> name,
      adapter: __MODULE__,
      plug: nil,
      receive_timeout: @receive_ms[kind]
    ]
  end

  @impl Transport
  def handle_message(_handle, _message), do: :unknown

  @doc "Hands a piece of the answer `id` from `peer` to the process that asked."
  @spec take(String.t(), String.t(), map()) :: :ok | :gone
  def take(peer, id, piece) do
    case Registry.lookup(@registry, key(id)) do
      [{_pid, {^peer, ref}}] ->
        send(ref, {:line_piece, ref, piece})
        :ok

      _nobody_or_another_machine ->
        :gone
    end
  end

  @doc false
  # What Req calls with a request that is ready to go.
  def run(%Req.Request{url: %URI{host: name}} = request) do
    method = request.method |> to_string() |> String.upcase()
    path = request.url.path || "/"

    case LineRoutes.group(method, path) do
      nil ->
        {request,
         refused("#{name} only connects to this machine, so that does not work from here yet.")}

      group ->
        ask(request, name, group, %{method: method, path: path})
    end
  end

  defp ask(request, name, group, asked) do
    id = Ecto.UUID.generate()

    text =
      Jason.encode!(
        Map.merge(asked, %{
          id: id,
          query: request.url.query || "",
          key: key_shown(request),
          body: request.body && IO.iodata_to_binary(request.body),
          headers:
            for(
              name <- @forwarded,
              [value | _] <- [Req.Request.get_header(request, name)],
              do: [name, value]
            )
        })
      )

    send_it = fn -> Line.request(name, group, text, &wait(request, name, id, &1)) end

    case sent(send_it, name, group, text) do
      {:error, :too_long} ->
        {request, refused("That is too long to go over this connection.")}

      # Nothing went out.
      {:error, :offline} ->
        {request, %Req.TransportError{reason: :econnrefused}}

      {:error, :outdated} ->
        {request, refused("#{name} needs a newer Ontic for that. Update it there.")}

      answer ->
        answer
    end
  end

  defp sent(_send_it, _name, _group, text) when byte_size(text) > @max_body,
    do: {:error, :too_long}

  defp sent(send_it, name, "acts", _text) do
    case send_it.() do
      {_request, %Req.TransportError{reason: :closed}} = lost ->
        again = if back?(name, div(@back_ms, @look_ms)), do: send_it.()
        if again in [nil, {:error, :offline}], do: lost, else: again

      answer ->
        answer
    end
  end

  defp sent(send_it, _name, _group, _text), do: send_it.()

  defp back?(_name, 0), do: false

  defp back?(name, looks) do
    if Line.answers?(name, "acts") do
      true
    else
      Process.sleep(@look_ms)
      back?(name, looks - 1)
    end
  end

  defp key_shown(request) do
    with ["Bearer " <> key | _] <- Req.Request.get_header(request, "authorization"), do: key
  end

  # Registered before the request goes out, so the first piece finds this process.
  defp wait(request, name, id, ref) do
    {:ok, _} = Registry.register(@registry, key(id), {name, ref})

    fn ->
      try do
        wait_ms = request.options[:receive_timeout] || @receive_ms.rpc
        pieces(request, Req.Response.new(), ref, 0, wait_ms)
      after
        Registry.unregister(@registry, key(id))
        flush(ref)
      end
    end
  end

  defp pieces(request, response, ref, n, wait_ms) do
    receive do
      {:line_piece, ^ref, %{n: ^n} = piece} ->
        response = if piece.head, do: headed(request, response, piece.head), else: response

        case add(request, response, piece.data) do
          {:cont, {request, response}} when piece.last? -> {request, collected(response, :done)}
          {:cont, {request, response}} -> pieces(request, response, ref, n + 1, wait_ms)
          {:halt, answer} -> answer
          :too_long -> {request, refused("That answer is too long to come over this connection.")}
        end

      # One is missing, or that machine broke off.
      {:line_piece, ^ref, _other} ->
        collected(response, :halt)
        {request, closed()}

      {:DOWN, ^ref, :process, _pid, _why} ->
        collected(response, :halt)
        {request, closed()}
    after
      wait_ms ->
        collected(response, :halt)
        {request, %Req.TransportError{reason: :timeout}}
    end
  end

  defp headed(request, response, %{"status" => status, "headers" => headers}) do
    headers =
      for [name, value] <- headers,
          reduce: %{},
          do: (all -> Map.update(all, name, [value], &(&1 ++ [value])))

    collecting(%{response | status: status, headers: headers}, request.into)
  end

  # As Req does it itself: a good answer goes into what the caller gave, such as a file.
  defp collecting(%{status: 200} = response, into) when into != nil and not is_function(into),
    do: Req.Response.put_private(response, :line_into, Collectable.into(into))

  defp collecting(response, _into), do: response

  defp collected(%{private: %{line_into: {acc, collect}}} = response, how) do
    body = collect.(acc, how)
    %{response | body: body, private: Map.delete(response.private, :line_into)}
  end

  defp collected(response, _how), do: response

  defp add(request, response, ""), do: {:cont, {request, response}}

  defp add(request, %{private: %{line_into: {acc, collect}}} = response, data) do
    acc = collect.(acc, {:cont, data})
    {:cont, {request, Req.Response.put_private(response, :line_into, {acc, collect})}}
  end

  defp add(%{into: fun} = request, response, data) when is_function(fun, 2),
    do: fun.({:data, data}, {request, response})

  defp add(request, %{body: body} = response, data) do
    if byte_size(body) + byte_size(data) > @max_whole,
      do: :too_long,
      else: {:cont, {request, %{response | body: body <> data}}}
  end

  defp flush(ref) do
    receive do
      {:line_piece, ^ref, _piece} -> flush(ref)
    after
      0 -> :ok
    end
  end

  defp closed, do: %Req.TransportError{reason: :closed}

  defp refused(why) do
    Req.Response.new(
      status: 422,
      headers: %{"content-type" => ["application/json"]},
      body: Jason.encode!(%{error: why})
    )
  end

  defp key(id), do: Ontic.Runtime.registry_key({__MODULE__, id})
end
