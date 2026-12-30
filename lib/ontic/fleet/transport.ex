defmodule Ontic.Fleet.Transport do
  @moduledoc """
  The channel from this machine to a peer's agent endpoint
  (ontic.decision.fleet_transport). A transport opens one channel per
  peer generation and closes it; requests travel over it as plain HTTP
  through Req, with the options `req_options/2` gives.

  `Ontic.Fleet.Transport.SshTunnel` is the one real transport: a
  persistent `ssh -N -L` to a Unix socket. CI runs a stub transport whose
  requests reach `Req.Test`, so no test opens a socket.

  The owner of a channel, an `Ontic.Fleet.Peer`, hands every message it
  does not know to `handle_message/2`, which says whether the channel
  wrote to stderr or went down.
  """

  @typedoc "An open channel, as the transport describes it."
  @type handle :: map()

  @typedoc "Why a channel could not open or went down."
  @type failure :: :auth_error | :offline

  @doc """
  Opens a channel to `peer` for generation `gen`, or `:once` for a single call,
  owned by the calling process. Answers the handle, or the failure and a line
  saying why.
  """
  @callback open(peer :: map(), gen :: pos_integer() | :once) ::
              {:ok, handle()} | {:error, failure(), String.t()}

  @doc "Closes the channel. Closing one already gone is fine."
  @callback close(handle()) :: :ok

  @doc """
  The Req options that send a request over the channel: `:rpc` for a
  short call, `:stream` for the event stream.
  """
  @callback req_options(handle(), :rpc | :stream) :: keyword()

  @doc """
  What a message the owner received means for the channel: stderr text,
  the channel going down, or `:unknown` when it is not the channel's.
  """
  @callback handle_message(handle(), message :: term()) ::
              {:stderr, String.t()} | {:down, term()} | :unknown

  @doc """
  The transport in use: `config :ontic, Ontic.Fleet, transport:`, the
  SSH tunnel by default.
  """
  @spec impl() :: module()
  def impl, do: Keyword.get(Ontic.Env.get(Ontic.Fleet, []), :transport, __MODULE__.SshTunnel)

  @auth_patterns [
    "permission denied",
    "host key verification failed",
    "too many authentication failures",
    "no such identity",
    "administratively prohibited",
    "remote host identification has changed",
    "load key",
    "bad permissions"
  ]

  @doc """
  Sorts what ssh wrote to stderr into the two failures a page shows:
  `:auth_error` when the peer refused the key or the forward, so the owner
  has to fix a key or authorized_keys, and `:offline` for everything
  else, which a retry can fix on its own.
  """
  @spec classify(String.t()) :: failure()
  def classify(stderr) when is_binary(stderr) do
    text = String.downcase(stderr)
    if Enum.any?(@auth_patterns, &String.contains?(text, &1)), do: :auth_error, else: :offline
  end
end
