defmodule OnticWeb.Paths do
  @moduledoc """
  The paths that `~p` writes. They are those of `OnticWeb.Endpoint`, and in a process that has a
  prefix each starts with it.

  Phoenix keeps the prefix of its paths with an endpoint, and `~p` takes the one it was compiled
  with. A page that is also shown under another address (ontic.decision.peer_ui_embed) needs it
  per process: `put_prefix/1` runs in the process that draws the page, for its first request and
  again for its socket.
  """
  alias OnticWeb.Endpoint

  @key {__MODULE__, :prefix}

  @doc "From now on each path in this process starts with `prefix`, such as `/peer-ui/annex`."
  @spec put_prefix(String.t()) :: :ok
  def put_prefix("/" <> _ = prefix) do
    Process.put(@key, prefix)
    :ok
  end

  @doc "What each path in this process starts with, empty on a page of this Ontic's own."
  @spec prefix() :: String.t()
  def prefix, do: Process.get(@key, "")

  @doc "Whether this process draws a page of this machine for a frame in the Ontic of another one."
  @spec framed?() :: boolean()
  def framed?, do: prefix() != ""

  @doc "This machine in a sentence: by its name in a frame, which another machine shows."
  @spec this_machine() :: String.t()
  def this_machine, do: if(framed?(), do: Ontic.Instances.name(), else: "this machine")

  # What Phoenix.VerifiedRoutes asks an endpoint for.

  @doc false
  def path(path), do: prefix() <> Endpoint.path(path)

  @doc false
  def static_path(path), do: prefix() <> Endpoint.static_path(path)

  @doc false
  def static_integrity(path), do: Endpoint.static_integrity(path)

  @doc false
  def static_url, do: Endpoint.static_url()

  @doc false
  def url, do: Endpoint.url()
end
