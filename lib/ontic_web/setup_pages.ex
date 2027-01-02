defmodule OnticWeb.SetupPages do
  @moduledoc """
  The setup pages of linked machines, opened from here in a frame (ontic.decision.peer_ui_embed):
  whether one can open, why not, and where a link in it leads. `OnticWeb.PeerUi` carries the page.
  """
  use OnticWeb, :verified_routes

  alias Ontic.Fleet.{Peer, Protocol, Store, Tickets}
  alias Ontic.Instances
  alias Ontic.Safety.Switches
  alias OnticWeb.PageLinks

  @doc """
  The address here of the page `path` of the linked machine `name`, its settings unless told, when
  its setup pages open in a frame.
  """
  @spec path(String.t(), String.t()) :: String.t() | nil
  def path(name, path \\ "/settings"),
    do: if(why_not(name) in [nil, :away], do: PageLinks.there(name, "/setup" <> path))

  @doc "Whether setup pages of linked machines open in here at all, as the owner has it."
  @spec here?() :: boolean()
  def here?, do: Switches.on?(:setup_pages)

  @doc """
  Where the page `path` of `name` opens on that machine itself, for a new tab. Nil when it did not
  say an address, as one that is reached over a tunnel alone.
  """
  @spec there(String.t(), String.t()) :: String.t() | nil
  def there(name, path) do
    with %{snapshot: %{"address" => "https://" <> _ = address}} <- Store.get(name),
         {:ok, %URI{userinfo: nil, query: nil, fragment: nil} = uri} <- URI.new(address),
         true <- uri.host not in [nil, ""] and uri.path in [nil, "/"] do
      to_string(%{uri | path: nil}) <> path
    else
      _none -> nil
    end
  end

  @doc """
  Why no setup page of `name` opens here, in words for the owner. It is nil when one does, and
  `:away` while that machine does not answer and nothing else is known against it.
  """
  @spec why_not(String.t()) :: String.t() | :away | nil
  def why_not(name) do
    peer = Store.get(name)

    cond do
      peer == nil -> "#{name} is not linked to this machine."
      not here?() -> turned_off()
      Store.reads_only?(peer) or not peer.enabled -> only_connects(name)
      # What it said last counts while it is away.
      peer[:snapshot] != nil and not Protocol.knows?(peer, :setup_pages) -> older(name)
      peer[:snapshot] != nil and not setup_pages?(peer.snapshot) -> not_managed(name)
      peer.status != :online or peer[:snapshot] == nil -> :away
      true -> nil
    end
  end

  defp setup_pages?(snapshot), do: get_in(snapshot, ["capabilities", "setup_pages"]) == true

  defp turned_off,
    do:
      "Setup pages of linked machines do not open in here. You turned that off in Settings, Safety."

  defp older(name), do: "Update #{name} to open its settings here."

  defp only_connects(name),
    do:
      "#{name} only connects to this machine, so its setup pages do not open here. Open them on #{name}."

  defp not_managed(name),
    do: "This machine does not manage all of #{name}, so its setup pages open only there."

  @doc """
  Asks `name` whether it shows its pages here now. The snapshot can be older than what the owner
  took away there.
  """
  @spec ask(String.t()) :: :ok | :away | {:refused, String.t()}
  def ask(name) do
    case pass(name, []) do
      {:ok, _cookies} -> :ok
      no -> no |> why(name) |> refused()
    end
  end

  # What this machine knows says more than a bare refusal: one on an older Ontic has no such page.
  defp why(no, name) do
    case why_not(name) do
      words when is_binary(words) -> words
      _nothing when no == :refused -> not_managed(name)
      _nothing -> :away
    end
  end

  defp refused(:away), do: :away
  defp refused(words), do: {:refused, words}

  @doc """
  Has `name` give the pass in `headers` more time, or make one, and answers the cookies it set.
  """
  @spec pass(String.t(), [{String.t(), String.t()}]) :: {:ok, [String.t()]} | :refused | :away
  def pass(name, headers) do
    with {:ok, req} <- Peer.rpc(name),
         {:ok, %{status: status} = answer} <-
           Req.get(req, url: "/peer/v1/page/pass", headers: headers ++ serves(), redirect: false) do
      cond do
        status == 204 -> {:ok, Req.Response.get_header(answer, "set-cookie")}
        status in [401, 403, 404] -> :refused
        true -> :away
      end
    else
      _offline -> :away
    end
  end

  @doc "What tells that machine which domains this one serves."
  @spec serves() :: [{String.t(), String.t()}]
  def serves,
    do: [{"x-ontic-domains", Enum.map_join(Instances.local_domains(), ",", &to_string/1)}]

  # They list the things of all machines, so they open as they are.
  @lists ~w(/ /threads /agents /projects /sessions /schedules /usage /tickets)

  @doc """
  Where a link to `path` in a page of `name` leads here, or nil for a page that opens only there.
  """
  @spec where(String.t(), String.t()) :: String.t() | nil
  def where(name, path) do
    %URI{path: page} = uri = URI.parse(path)
    starts? = match?(%{"start" => _, "board" => _}, URI.decode_query(uri.query || ""))

    case String.split(page || "/", "/", trim: true) do
      ["agents", "new"] -> "/agents"
      ["projects", "new"] -> "/projects"
      ["projects", slug, "edit"] -> PageLinks.there(name, "/projects/" <> slug)
      ["projects", _slug] -> PageLinks.there(name, path)
      ["projects", _slug, "archive"] -> PageLinks.there(name, path)
      ["schedules", "commands", _id] -> PageLinks.there(name, path)
      ["evals" | _any] -> PageLinks.there(name, path)
      [place, _one] when place in ~w(chat agents sessions) -> PageLinks.there(name, path)
      ["tickets", board, id] -> ~p"/tickets/#{Tickets.slug(name, board)}/#{id}"
      ["tickets", "new"] -> on_board("/tickets/new", uri, name)
      ["workers"] when starts? -> on_board("/workers", uri, name)
      ["memory"] -> "/memory?" <> with_machine(uri, name)
      _list_or_none -> list(name, path, page || "/")
    end
  end

  defp list(name, path, page) do
    case PageLinks.place(path, name) do
      {:ok, to} -> to
      _away_or_none -> if page in @lists, do: page
    end
  end

  # A form here that takes a board of a linked machine by its name here.
  defp on_board(page, uri, name) do
    case URI.decode_query(uri.query || "") do
      %{"board" => board} = params ->
        page <> "?" <> URI.encode_query(%{params | "board" => Tickets.slug(name, board)})

      _none ->
        page
    end
  end

  defp with_machine(uri, name),
    do: (uri.query || "") |> URI.decode_query() |> Map.put("instance", name) |> URI.encode_query()
end
