defmodule OnticWeb.PageLinks do
  @moduledoc """
  The pages of Ontic that agent prose may link beside its projects, agents, threads and
  sessions (ontic.web.threads.req.entity_links): the main pages with their filters, one
  artifact, a shown image and what a linked machine runs.

  Agent text never becomes an href. `href/1` checks a path and builds the address again from
  what it knows, and `place/2` says where it leads for whoever reads it here.
  """
  alias Ontic.Fleet.MachineNames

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
    "/usage" => ~w(tab period by login thread),
    "/memory" => [],
    "/evals" => [],
    "/instances" => [],
    "/settings" => [],
    "/settings/safety" => [],
    "/settings/services" => [],
    "/settings/devices" => [],
    "/settings/shortcuts" => [],
    "/updates" => ["build"]
  }
  # The pages that show linked machines' things beside this one's, and the filter for one machine.
  @shared %{
    "/artifacts" => "machine",
    "/prs" => "instance",
    "/workers" => "instance",
    "/tickets" => nil,
    "/schedules" => nil,
    "/threads" => nil,
    "/updates" => nil
  }
  @image ~r"\A/files/a/[A-Za-z0-9][A-Za-z0-9_-]{0,127}(?:\.[a-z0-9]{1,8})?\z"
  @linked ~r"\A/instances/[A-Za-z0-9][A-Za-z0-9_-]{0,62}/(?:chat|projects|agents|sessions)/[a-z0-9][a-z0-9-]{0,62}\z"
  # A linked machine's settings, which this one shows on a page of its own.
  @settings ~r"\A/instances/[A-Za-z0-9][A-Za-z0-9_-]{0,62}/settings\z"
  @linked_parts ~r"\A/instances/([^/]+)(/.+)\z"
  @own ~r"\A/(?:chat|projects|agents|sessions)/[a-z0-9][a-z0-9-]{0,62}\z"
  # Where a link names a file on disk and no page.
  @disk ~w(Applications Library Users Volumes bin dev etc home mnt opt private root run srv tmp usr var)
  # A board's slug is its folder's name, so only what ends a path is out.
  @ticket ~r"\A/tickets/([^\s/?#()<>\"']{1,80})/([a-z][a-z0-9]{0,15}-[a-z0-9]{2,12}(?:\.\d{1,6}){0,4})(?:[?#].*)?\z"
  @max 400

  @doc "The address of the page `url` names, built from its checked parts, or nil."
  @spec href(String.t()) :: String.t() | nil
  def href("/" <> _ = url) when byte_size(url) <= @max do
    if url =~ @image or url =~ @linked or url =~ @settings, do: url, else: page(url)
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
  Where the page `url` of Ontic, as an agent of the linked machine `from` wrote it, or of this
  one with nil, opens on this machine (ontic.web.threads.req.links_between_machines). `:away` is a
  page that nobody gets to from here, and nil no page of Ontic.

  A path with no machine in it means `from`. In `/instances/<name>/...` the name is the one
  that `from` has for that machine, its own included, and it opens under the name it has here,
  or as this machine's own page.
  """
  @spec place(String.t(), String.t() | nil) :: {:ok, String.t()} | :away | nil
  def place(url, from) do
    cond do
      not is_binary(url) or byte_size(url) > @max ->
        nil

      url =~ @own ->
        {:ok, if(from, do: there(from, url), else: url)}

      url =~ @linked or url =~ @settings ->
        @linked_parts |> Regex.run(url, capture: :all_but_first) |> machine(from)

      href = href(url) ->
        if(from, do: on(href, from), else: href) |> found()

      true ->
        nil
    end
  end

  defp machine([name, path], from) do
    case MachineNames.find(name, from) do
      :here -> {:ok, path}
      {:linked, here} -> {:ok, there(here, path)}
      nil -> :away
    end
  end

  defp found(nil), do: :away
  defp found(href), do: {:ok, href}

  # The page that shows the things of `instance` here, or nil for one that shows this machine's alone.
  defp on("/files/a/" <> _ = href, instance), do: there(instance, href)
  defp on("/settings" = href, instance), do: there(instance, href)

  defp on(href, instance) do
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

  @doc "What to call the page `href` of Ontic on a button: \"Settings\", or \"thread on annex\"."
  @spec title(String.t()) :: String.t()
  def title("/instances/" <> rest) do
    case String.split(rest, "/") do
      [machine, "settings"] -> "the settings of #{URI.decode(machine)}"
      [machine | _] = parts -> "#{words(Enum.join(parts, "/"))} on #{URI.decode(machine)}"
    end
  end

  def title("/prs" <> _), do: "Pull requests"
  def title("/files/" <> _), do: "the picture"

  def title(href),
    do: href |> URI.parse() |> Map.fetch!(:path) |> Path.basename() |> String.capitalize()

  @doc "What to call the page at `path` where the agent wrote no words for it."
  @spec words(String.t()) :: String.t()
  def words(path) do
    case path |> String.split("/") |> Enum.take(-2) do
      ["chat", _id] -> "thread"
      ["sessions", _id] -> "session"
      [_kind, name] -> name
    end
  end

  @doc """
  Keeps which thread this process shows, for `at?/1` and `from/0`: its paths, and the linked
  machine that runs it. A page of anything else has no paths and no machine.
  """
  @spec stand_at([String.t()], String.t() | nil) :: :ok
  def stand_at(paths, from \\ nil) do
    Process.put(__MODULE__, {paths, from})
    :ok
  end

  @doc "Whether `href` is the thread that the page shows already."
  @spec at?(String.t()) :: boolean()
  def at?(href), do: href in elem(stands(), 0)

  @doc "The linked machine that runs the thread on this page, or nil."
  @spec from() :: String.t() | nil
  def from, do: elem(stands(), 1)

  defp stands, do: Process.get(__MODULE__, {[], nil})

  @doc "Whether `url` reads as a page of Ontic, known or not, and not as a file on disk."
  @spec like_a_page?(String.t()) :: boolean()
  def like_a_page?("//" <> _), do: false

  def like_a_page?("/" <> rest) when rest != "" and byte_size(rest) < @max do
    [first | _] = String.split(rest, ["/", "?", "#"], parts: 2)
    first not in @disk and not String.contains?(first, ".")
  end

  def like_a_page?(_url), do: false
end
