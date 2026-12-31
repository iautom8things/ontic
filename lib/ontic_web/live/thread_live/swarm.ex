defmodule OnticWeb.ThreadLive.Swarm do
  @moduledoc """
  The thread page's half of a swarm it coordinates (ontic.web.threads.req.swarm_card).

  `view/1` reads what `OnticWeb.SwarmComponents` draws. The page keeps the ones it drew in
  `swarms`, by id, which stays empty for a thread without one. `{:swarm_changed, id}` and a
  change of one of its workers read them again.
  """
  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveView, only: [connected?: 1, put_private: 3]

  alias Ontic.{Artifacts, Swarms, Workers}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Agents.Icon
  alias Ontic.Workers.Worker
  alias Ontic.Worktrees.Diff
  alias OnticWeb.{DiffComponents, ThreadGuard}

  @type member :: %{
          handle: String.t(),
          title: String.t(),
          path: String.t() | nil,
          harness: atom() | nil,
          role: :author | :reviewer,
          ref: String.t() | nil,
          machine: String.t() | nil,
          mark: term(),
          presence: Ontic.Agents.Presence.t() | :unknown
        }

  @type t :: %{
          id: String.t(),
          goal: String.t(),
          status: Swarms.Swarm.status(),
          members: [member()],
          newest: Swarms.post() | nil,
          home: %{machine: String.t(), thread: String.t() | nil, path: String.t() | nil} | nil
        }

  @doc "The swarm `id` as its card draws it, or nil."
  @spec view(String.t()) :: t() | nil
  def view(id) do
    with %{} = swarm <- Swarms.get(id), do: read(swarm)
  end

  @doc "The swarm that the thread coordinates now or did last, or nil."
  @spec of_thread(map() | nil) :: t() | nil
  def of_thread(thread) do
    with {_type, _id} = target <- ThreadGuard.watch_target(thread),
         %{} = swarm <- Swarms.of_coordinator(target),
         do: read(swarm)
  end

  defp read(swarm) do
    {leads, members} = swarm.id |> Swarms.members() |> Enum.split_with(&(&1.role == :coordinator))
    here = for %{ref: ref, machine: nil} when ref != nil <- members, do: ref
    views = Map.new(ThreadGuard.worker_views_by_refs(here), &{&1.worker.ticket_ref, &1})
    there = if Enum.any?(members, & &1.machine), do: linked(), else: %{}

    %{
      id: swarm.id,
      goal: swarm.goal,
      status: swarm.status,
      members:
        for m <- members do
          if m.machine,
            do: linked_member(m, there[{m.machine, m.ref}]),
            else: member(m, views[m.ref])
        end,
      newest: List.first(Swarms.posts(swarm.id, limit: 1)),
      home: swarm.home && home(swarm.home, List.first(leads))
    }
  end

  # The board is on another machine, and so is the thread the swarm began in. A chat agent that
  # coordinates has no thread to open there.
  defp home(machine, %{machine: machine, thread_id: id}) when is_binary(id),
    do: %{machine: machine, thread: id, path: Remote.thread_path(machine, id)}

  defp home(machine, _lead), do: %{machine: machine, thread: nil, path: nil}

  # What the linked machines last said of their workers. Nothing goes over the network.
  defp linked, do: Map.new(Remote.agents(), &{{&1.instance, &1.slug}, &1})

  defp linked_member(member, row) do
    %{
      handle: member.handle,
      title: member.title || member.ref || "Starting",
      path: member.ref && Remote.thread_path(member.machine, member.ref),
      harness: (row && row.harness) || member.harness,
      role: member.role,
      ref: member.ref,
      machine: member.machine,
      mark: (row && row.mark) || Icon.mark_for(%Worker{}),
      presence: linked_presence(member, row)
    }
  end

  defp linked_presence(%{ref: nil}, _row), do: :idle
  defp linked_presence(_member, %{down: true}), do: :off
  defp linked_presence(_member, %{} = row), do: row.own_presence || row.presence

  # A machine that only connects to this one sends no list of its workers.
  defp linked_presence(%{machine: machine}, nil),
    do: if(match?(%{snapshot: %{}}, Store.get(machine)), do: :off, else: :unknown)

  # A member whose worker is being started has no worker yet.
  defp member(member, view) do
    session = view && view.session

    %{
      handle: member.handle,
      title: member.title || member.ref || "Starting",
      path: member.ref && "/chat/" <> member.ref,
      harness: (session && session.harness) || member.harness,
      role: member.role,
      ref: member.ref,
      machine: nil,
      mark: Icon.mark_for((view && view.worker) || %Worker{}),
      presence: if(view, do: ThreadGuard.view_presence(view), else: :idle)
    }
  end

  ## The board

  @tabs ~w(board members artifacts)
  @page 50
  @found_in 500

  @typedoc "The opened board: `found` is nil until the worktrees were read, `say` what a post got back, `asks` what the foot asks about and `refused` why that did not happen."
  @type board :: %{
          id: String.t(),
          tab: String.t(),
          posts: [map()],
          earlier?: boolean(),
          found: map() | nil,
          opened: %{String.t() => :loading | String.t() | map()},
          say: String.t() | nil,
          asks: :stop | :delete | nil,
          refused: String.t() | nil
        }

  @doc "The board of the swarm `id` on `tab`, with what `before` had when it is the same one."
  @spec open(String.t(), String.t() | nil, board() | nil) :: board()
  def open(id, tab, before) do
    tab = if tab in @tabs, do: tab, else: "board"

    case before do
      %{id: ^id} ->
        %{before | tab: tab}

      _other ->
        %{id: id, tab: tab, found: nil, opened: %{}, say: nil, asks: nil, refused: nil}
        |> Map.merge(page(id, limit: @page))
    end
  end

  @doc "Adds the posts that came since."
  @spec newer(board()) :: board()
  def newer(board) do
    last = List.last(board.posts)
    new = Swarms.posts(board.id, after: if(last, do: last.n, else: 0), limit: @page)
    %{board | posts: board.posts ++ Enum.map(new, &parts/1)}
  end

  @doc "Adds the page of posts before the first one."
  @spec earlier(board()) :: board()
  def earlier(%{posts: [first | _]} = board) do
    page = page(board.id, before: first.n, limit: @page)
    %{board | posts: page.posts ++ board.posts, earlier?: page.earlier?}
  end

  def earlier(board), do: board

  defp page(id, opts) do
    posts = Swarms.posts(id, opts)
    %{posts: Enum.map(posts, &parts/1), earlier?: match?([%{n: n} | _] when n > 1, posts)}
  end

  @doc "Writes a post as the owner. `handles` come from what they picked in the field."
  @spec write(board(), String.t(), [String.t()]) :: {:ok, board()} | {:error, board()}
  def write(board, text, handles) do
    case Swarms.post(Workers.owner(), board.id, text, handles) do
      {:ok, answer} -> {:ok, newer(%{board | say: answer.note})}
      {:error, why} -> {:error, %{board | say: why}}
    end
  end

  @doc "Has the foot of the board ask about `what`, or about nothing."
  @spec ask(board(), :stop | :delete | nil) :: board()
  def ask(board, what), do: %{board | asks: what, refused: nil}

  @doc "Stops the swarm as the owner."
  @spec stop(board()) :: {:ok, board()} | {:error, board()}
  def stop(board) do
    case Swarms.stop(Workers.owner(), board.id) do
      {:ok, _stopped} -> {:ok, ask(board, nil)}
      {:error, why} -> {:error, %{board | asks: nil, refused: why}}
    end
  end

  @doc "Deletes the board as the owner."
  @spec delete(board()) :: :ok | {:error, board()}
  def delete(board) do
    with {:error, why} <- Swarms.delete(Workers.owner(), board.id),
         do: {:error, %{board | asks: nil, refused: why}}
  end

  @doc "The row of a changed file on the board, by where it stands, whose it is and its path."
  @spec file_key(String.t(), String.t(), String.t()) :: String.t()
  def file_key(at, by, path), do: "#{at}-#{by}-#{:erlang.phash2(path)}"

  @doc "The lines of a changed file, or one sentence that says why they do not show."
  @spec lines(String.t(), String.t(), String.t()) :: map() | String.t()
  def lines(id, by, path) do
    case Swarms.change_lines(id, by, path) do
      {:ok, lines} -> Map.take(lines, [:lines, :cut])
      {:error, why} when is_atom(why) -> DiffComponents.hold_words(why) <> "."
      {:error, why} -> why
    end
  end

  @doc "What the members changed in their worktrees and the pictures they made. It reads files."
  @spec found(t()) :: %{
          changes: [map()],
          unread: [map()],
          failed: [map()],
          images: [{String.t(), [map()]}]
        }
  def found(view) do
    shown =
      for %{from: from, shows: [_ | _] = shows} <- Swarms.posts(view.id, limit: @found_in),
          %{kind: :image} = image <- shows,
          do: {from, image(image)}

    shown = shown |> Enum.uniq() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    images =
      for %{ref: ref, handle: handle, machine: machine} when ref != nil <- view.members,
          shown = Map.get(shown, handle, []),
          made = if(machine, do: [], else: made(ref, shown)),
          shown != [] or made != [],
          do: {handle, %{shown: shown, made: made}}

    {failed, read} = Enum.split_with(Swarms.changes(view.id), &is_map_key(&1, :failed))
    {unread, changes} = Enum.split_with(read, &is_map_key(&1, :unread))

    failed =
      for %{handle: handle, failed: why, error: error} <- failed do
        what = "Reading what the swarm member @#{handle} changed"
        %{handle: handle, why: why, failure: failure(view.id, what, error)}
      end

    %{changes: changes, unread: unread, failed: failed, images: images}
  end

  @doc "What `found/1` gives when it stopped: the failure that Diagnose takes."
  @spec unread(String.t(), term()) :: %{failure: map()}
  def unread(id, reason) do
    what = "Reading what the members of a swarm changed"
    %{failure: failure(id, what, Exception.format_exit(reason))}
  end

  defp failure(id, what, error) do
    %{
      what: what,
      error: error,
      at: DateTime.utc_now(),
      records: [{"swarm", id}],
      modules: ["OnticWeb.ThreadLive.Swarm", "Ontic.Swarms"]
    }
  end

  # A picture that a post shows too stands there once, by the name of its stored file.
  defp made(ref, shown) do
    for %{content_type: "image", key: "n-" <> id} = row <-
          Artifacts.list({:thread, {:worker, ref}}),
        file = Path.basename(row[:path] || ""),
        not Enum.any?(shown, &String.ends_with?(&1.id, "-" <> file)),
        do: %{href: "/files/artifacts/" <> id, name: row.name}
  end

  @doc "A post of `Ontic.Swarms.posts/2` as the board draws it: a diff in its text is a changed file."
  @spec parts(map()) :: map()
  def parts(post) do
    parts =
      ~r/^```(?:diff|patch)[ \t]*\n.*?^```[ \t]*$/ms
      |> Regex.split(post.text, include_captures: true)
      |> Enum.map(&part/1)
      |> Enum.reject(&(is_binary(&1) and String.trim(&1) == ""))

    {images, changes} = Enum.split_with(post.shows, &(&1.kind == :image))
    images = Enum.map(images, &image/1)
    changes = for change <- changes, do: Map.merge(%{old: nil, hold: nil}, change)
    Map.merge(post, %{parts: parts, images: images, changes: changes})
  end

  # A picture of a member on a linked machine opens through that machine.
  defp image(image), do: Map.put(image, :instance, image[:machine])

  defp part("```" <> _ = fence) do
    text = fence |> String.split("\n") |> Enum.slice(1..-2//1) |> Enum.join("\n")

    with [path] <- Regex.run(~r/^\+\+\+ (?:b\/)?(\S+)/m, text, capture: :all_but_first),
         [_ | _] = lines <- Diff.parse(text) do
      count = fn kind -> Enum.count(lines, &(&1.kind == kind)) end
      added = count.(:add)

      %{
        file: %{
          path: path,
          old: nil,
          status: :modified,
          added: added,
          deleted: count.(:del),
          hold: nil
        },
        lines: lines
      }
    else
      _no_diff -> fence
    end
  end

  defp part(text), do: text

  ## The page

  def known(socket), do: Map.get(socket.assigns, :swarms, %{})

  @doc "Keeps a swarm the page draws and listens for its changes."
  def keep(socket, nil), do: socket

  def keep(socket, %{id: id} = view) do
    socket
    |> listen(id)
    |> assign(swarms: Map.put(known(socket), id, view))
  end

  @doc "Lets go of a swarm that was deleted."
  def drop(socket, id), do: assign(socket, swarms: Map.delete(known(socket), id))

  # A page that comes back to a thread holds its topic already.
  defp listen(socket, id) do
    heard = socket.private[:swarm_topics] || MapSet.new()

    if connected?(socket) and id not in heard do
      :ok = Swarms.subscribe(id)
      put_private(socket, :swarm_topics, MapSet.put(heard, id))
    else
      socket
    end
  end
end
