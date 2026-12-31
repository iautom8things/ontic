defmodule OnticWeb.PageLinks do
  @moduledoc """
  The pages of Ontic that agent prose may link beside its projects, agents, threads and
  sessions (ontic.web.threads.req.entity_links): the main pages with their filters, one
  artifact, a shown image and what a linked machine runs.

  Agent text never becomes an href. `href/1` checks a path and builds the address again from
  what it knows, and `on/2` points it at the machine whose thread wrote it.
  """

  # Each main page and what its address may hold.
  @pages %{
    "/artifacts" => ~w(q kind source project agent machine view item),
    "/prs" => ~w(q project state watcher target instance item),
    "/tickets" => ["board", "ticket" | Ontic.Bw.Listing.filters()],
    "/workers" => ~w(project instance status),
    "/watches" => [],
    "/schedules" => [],
    "/threads" => [],
    "/projects" => [],
    "/agents" => [],
    "/sessions" => [],
    "/usage" => [],
    "/memory" => [],
    "/evals" => []
  }
  # The pages that show linked machines' things beside this one's, and the filter for one machine.
  @shared %{
    "/artifacts" => "machine",
    "/prs" => "instance",
    "/workers" => "instance",
    "/tickets" => nil,
    "/schedules" => nil,
    "/threads" => nil
  }
  @image ~r"\A/files/a/[A-Za-z0-9][A-Za-z0-9_-]{0,127}(?:\.[a-z0-9]{1,8})?\z"
  @linked ~r"\A/instances/[A-Za-z0-9][A-Za-z0-9_-]{0,62}/(?:chat|projects|sessions)/[a-z0-9][a-z0-9-]{0,62}\z"
  # Where a link names a file on disk and no page.
  @disk ~w(Applications Library Users Volumes bin dev etc home mnt opt private root run srv tmp usr var)
  # A board's slug is its folder's name, so only what ends a path is out.
  @ticket ~r"\A/tickets/([^\s/?#()<>\"']{1,80})/([a-z][a-z0-9]{0,15}-[a-z0-9]{2,12}(?:\.\d{1,6}){0,4})(?:[?#].*)?\z"
  @max 400

  @doc "The address of the page `url` names, built from its checked parts, or nil."
  @spec href(String.t()) :: String.t() | nil
  def href("/" <> _ = url) when byte_size(url) <= @max do
    if url =~ @image or url =~ @linked, do: url, else: page(url)
  end

  def href(_url), do: nil

  defp page(url) do
    {path, query} =
      case String.split(url, "?", parts: 2) do
        [path, query] -> {path, query}
        [path] -> {path, ""}
      end

    with %{^path => keys} <- @pages, {:ok, params} <- params(query) do
      address(path, Map.take(params, keys))
    else
      _unknown -> nil
    end
  end

  defp params(query) do
    params = URI.decode_query(query)

    if Enum.all?(params, fn {_key, value} -> String.printable?(value) end),
      do: {:ok, params},
      else: :error
  rescue
    ArgumentError -> :error
  end

  defp address(path, params) when params == %{}, do: path
  defp address(path, params), do: path <> "?" <> URI.encode_query(params)

  @doc """
  The ticket whose page `url` names, as the key that `OnticWeb.Markdown.ticket_keys/1` has for
  it, or nil. The page builds the address again from the board that holds the ticket, so one that
  no visible board holds links nowhere.
  """
  @spec ticket(String.t()) :: {String.t(), String.t()} | nil
  def ticket("/tickets/" <> _ = url) when byte_size(url) <= @max do
    case Regex.run(@ticket, url, capture: :all_but_first) do
      [board, id] -> {board_key(board), id}
      nil -> nil
    end
  end

  def ticket(_url), do: nil

  @doc "The board `slug` as the first half of a `ticket/1` key, which no repository is named like."
  @spec board_key(String.t()) :: String.t()
  def board_key(slug), do: "/tickets/" <> slug

  @doc """
  The `href/1` address `href` as the linked machine `instance` means it, opened from here, or
  nil where this machine shows no such page of it.
  """
  @spec on(String.t(), String.t()) :: String.t() | nil
  def on("/files/a/" <> _ = href, instance), do: there(instance, href)

  def on(href, instance) do
    uri = URI.parse(href)

    with {:ok, key} <- Map.fetch(@shared, uri.path) do
      address(uri.path, shared(key, URI.decode_query(uri.query || ""), instance))
    else
      :error -> nil
    end
  end

  # Another machine's artifact is `machine--key` here, and one it has from a third stays that.
  defp shared("machine", %{"item" => item} = params, instance),
    do: %{params | "item" => if(item =~ "--", do: item, else: instance <> "--" <> item)}

  defp shared(nil, params, _instance), do: params
  defp shared(key, params, instance), do: Map.put_new(params, key, instance)

  @doc "`path` of the linked machine `instance`, opened from here."
  @spec there(String.t(), String.t()) :: String.t()
  def there(instance, path),
    do: "/instances/" <> URI.encode(instance, &URI.char_unreserved?/1) <> path

  @doc "Whether `url` reads as a page of Ontic, known or not, and not as a file on disk."
  @spec like_a_page?(String.t()) :: boolean()
  def like_a_page?("//" <> _), do: false

  def like_a_page?("/" <> rest) when rest != "" and byte_size(rest) < @max do
    [first | _] = String.split(rest, ["/", "?", "#"], parts: 2)
    first not in @disk and not String.contains?(first, ".")
  end

  def like_a_page?(_url), do: false
end
