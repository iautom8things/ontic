defmodule OnticWeb.ThreadLive.RemoteSwarm do
  @moduledoc """
  The card of a swarm that a thread on another of the owner's machines began
  (ontic.web.threads.req.linked_swarm), both ends of it.

  The machine that runs the thread sends the card with the line that says the swarm began
  (`OnticWeb.ThreadLive.RemoteLines`), and again when a member's state, a post or the swarm's
  status changes. An older page there reads the line alone. The machine the owner looks from
  turns it back into what `OnticWeb.SwarmComponents.card/1` draws.

  The board (ontic.web.threads.req.linked_swarm_board) is read only while it is open there
  (`OnticWeb.ThreadLive.RemoteBoard`): `board_json/4`, `found_json/3` and `lines_json/4`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Fleet, Instances, Repo, Swarms, UUID, Workers}
  alias Ontic.Agents.Icon
  alias Ontic.Ontology.Node
  alias Ontic.Workers.Worker
  alias OnticWeb.Peer.Scope
  alias OnticWeb.ThreadGuard
  alias OnticWeb.ThreadLive.{RemoteDiff, Swarm, Thread}

  @harnesses ~w(claude codex antigravity grok)a
  @presences ~w(waiting stuck working idle off unknown)a
  @statuses Ecto.Enum.values(Ontic.Swarms.Swarm, :status)
  # The card shows two lines of the newest post.
  @newest_max 500
  # The posts of one page of the board, as on the thread's own page.
  @page 50

  ## The machine that runs the thread

  @doc """
  What the card of the swarm `id` shows now, as JSON, or nil for one that was deleted.

  Of a member that a link for `only` may not know (`closed/2`) it has the handle and the state
  alone, and no newest post that this member wrote. A link that the owner opened the project to
  does not hear of a home on a third machine either.
  """
  @spec json(String.t(), Scope.reach()) :: map() | nil
  def json(id, only) do
    with %{} = view <- Swarm.view(id) do
      closed = closed(view, only)
      newest = if view.newest && view.newest.from not in closed, do: view.newest

      %{
        "id" => view.id,
        "goal" => view.goal,
        "status" => view.status,
        "members" => for(m <- view.members, do: member_json(m, m.handle in closed)),
        "newest" => newest && newest_json(newest),
        "home" =>
          if(view.home && not match?({:opened, _only}, only),
            do: %{"machine" => view.home.machine, "thread" => view.home.thread}
          )
      }
    end
  end

  @doc "The `json/2` of the swarm that `thread` coordinates now or did last, or nil."
  @spec of_thread(Thread.t(), Scope.reach()) :: map() | nil
  def of_thread(thread, only) do
    with {_type, _id} = target <- ThreadGuard.watch_target(thread),
         %{} = swarm <- Swarms.of_coordinator(target),
         true <- of_domain?(swarm, only) do
      json(swarm.id, only)
    else
      _none -> nil
    end
  end

  @doc """
  Whether a link that reads by `reach` may know of `swarm`. One that the coordinator of an opened
  thread leads goes along with that thread.
  """
  @spec of_domain?(map(), Scope.reach()) :: boolean()
  def of_domain?(_swarm, {:opened, _only}), do: true
  def of_domain?(swarm, only), do: only in [nil, swarm.domain]

  defp member_json(m, true), do: %{"handle" => m.handle, "presence" => m.presence}

  defp member_json(m, false) do
    %{
      "handle" => m.handle,
      "title" => m.title,
      "ref" => m.ref,
      "machine" => m.machine,
      "harness" => m.harness,
      "presence" => m.presence
    }
  end

  @doc """
  The handles of the members that a link for `only` may not know: a worker of the other domain,
  one whose checkout a project of it has, and one on a machine that does not serve `only`. A
  swarm checks this as they join, and a project or a link can change after that.
  """
  @spec closed(Swarm.t(), Scope.reach()) :: [String.t()]
  def closed(_view, nil), do: []
  def closed(view, only), do: for(m <- view.members, not open?(m, only), do: m.handle)

  # What project it works in is known on its own machine alone.
  defp open?(%{machine: "" <> _}, {:opened, _only}), do: false

  defp open?(%{machine: "" <> _ = machine}, only) do
    case Fleet.Outbox.pull_policy(machine) do
      {:configured, domains} -> only in domains
      _off_or_not_listed -> false
    end
  end

  # One that only starts has nothing to hide yet.
  defp open?(%{ref: nil}, _only), do: true

  defp open?(%{ref: ref}, only) do
    root = with %{worktree: root} <- Workers.get(ref), do: root
    Scope.member?(only, %{kind: :worker, id: ref}) and (root == nil or Scope.folder?(only, root))
  end

  # A member can have the handle "owner", so who wrote a post is not told by a word alone.
  defp newest_json(%{from: from, text: text}) do
    from |> by_json() |> Map.put("text", String.slice(text, 0, @newest_max))
  end

  defp by_json(from), do: if(is_atom(from), do: %{"by" => from}, else: %{"handle" => from})

  @doc """
  The swarm `id` that `thread` coordinates with a page of its board, the newest or the one
  `before` or `after` the post those name. Nil when it coordinates none by that id that a link
  for `only` may know.
  """
  @spec board_json(Thread.t(), String.t(), map(), Scope.reach()) :: map() | nil
  def board_json(thread, id, params, only) do
    with %{id: id} <- of(thread, id, only), %{} = view <- Swarm.view(id) do
      closed = closed(view, only)
      bounds = for key <- [:before, :after], n = count(params[to_string(key)]), do: {key, n}
      read = Swarms.posts(id, [limit: @page] ++ bounds)

      # The numbers read, so that a post which stays here does not look like one that got lost.
      Map.merge(json(id, only), %{
        "posts" => for(post <- read, post.from not in closed, do: post_json(post)),
        "first" => read != [] && hd(read).n,
        "last" => read != [] && List.last(read).n
      })
    end
  end

  defp of(thread, id, only) do
    with {:ok, id} <- UUID.cast_text(id),
         {_type, _id} = target <- ThreadGuard.watch_target(thread),
         %{} = swarm <- Swarms.get(id),
         true <- of_domain?(swarm, only) and Swarms.coordinates?(target, id) do
      swarm
    else
      _none -> nil
    end
  end

  defp count(text) do
    case Integer.parse(to_string(text)) do
      {n, ""} when n >= 0 -> n
      _other -> nil
    end
  end

  defp post_json(post) do
    post.from
    |> by_json()
    |> Map.merge(%{
      "n" => post.n,
      "to" => post.to,
      "text" => post.text,
      "at" => post.at,
      "shows" => post.shows
    })
  end

  @doc "What the members changed and the pictures they made, as `board_json/4` finds the swarm."
  @spec found_json(Thread.t(), String.t(), Scope.reach()) :: map() | nil
  def found_json(thread, id, only) do
    with %{id: id} <- of(thread, id, only), %{} = view <- Swarm.view(id) do
      closed = closed(view, only)
      found = Swarm.found(view)
      seen = seen(found.images, only)

      %{
        "changes" =>
          for change <- found.changes, change.handle not in closed do
            files = Enum.filter(change.files, &String.valid?(&1.path))
            keys = [:path, :old, :status, :added, :deleted, :hold]

            %{
              "handle" => change.handle,
              "branch" => change.branch,
              "files" => Enum.map(files, &Map.take(&1, keys))
            }
          end,
        "unread" =>
          for member <- found.unread, member.handle not in closed do
            %{"handle" => member.handle, "machine" => member.unread}
          end,
        "failed" =>
          for member <- found.failed, member.handle not in closed do
            %{"handle" => member.handle, "why" => member.why}
          end,
        "images" =>
          for {handle, %{shown: shown, made: made}} <- found.images, handle not in closed do
            made =
              for %{href: href, name: name} <- made, id = Path.basename(href), id in seen do
                %{"key" => "n-" <> id, "name" => name}
              end

            %{"handle" => handle, "shown" => Enum.map(shown, &image_json/1), "made" => made}
          end
      }
    end
  end

  # The ids of the pictures that the link may open (`Scope.artifacts/2`).
  defp seen(images, reach) do
    ids = for {_handle, %{made: made}} <- images, %{href: href} <- made, do: Path.basename(href)
    nodes = Repo.all(from n in Node, where: n.id in ^ids)
    nodes = if reach, do: Scope.artifacts(nodes, reach), else: nodes
    for %{id: id} <- nodes, do: id
  end

  defp image_json(image), do: Map.take(image, ~w(kind id name mime width height machine)a)

  @doc "The lines of a file that a member changed, or `words` that say why they do not show."
  @spec lines_json(Thread.t(), String.t(), map(), Scope.reach()) :: map() | nil
  def lines_json(thread, id, %{"by" => "" <> _ = by, "path" => "" <> _ = path}, only) do
    with %{id: id} <- of(thread, id, only),
         %{} = view <- Swarm.view(id),
         false <- by in closed(view, only) do
      case Swarm.lines(id, by, path) do
        %{lines: lines, cut: cut} ->
          %{"lines" => for(l <- lines, do: [l.kind, l.old, l.new, l.text]), "cut" => cut}

        words ->
          %{"words" => words}
      end
    else
      _none -> nil
    end
  end

  def lines_json(_thread, _id, _params, _only), do: nil

  @doc """
  Writes a post on the board of the swarm `id` that `thread` coordinates, stops the swarm or
  deletes its board, as the owner on the machine that a link for `only` comes from.

  The page there may be older than the swarm, so only a running one stops. A link for one
  domain wakes, stops and deletes nothing of a member that it may not know (`closed/2`).
  """
  @spec act(Thread.t(), String.t(), map(), Scope.reach()) ::
          {:ok, map()} | {:error, String.t()} | :unknown
  def act(thread, does, %{"id" => id} = params, only) when does in ~w(post stop delete) do
    with %{} = swarm <- of(thread, id, only),
         %{} = view <- Swarm.view(swarm.id) do
      do_act(does, swarm, closed(view, only), params)
    else
      _none -> {:error, "The thread has no such swarm."}
    end
  end

  def act(_thread, _does, _params, _only), do: :unknown

  defp do_act("post", swarm, closed, %{"text" => text, "to" => to, "message_id" => mid})
       when is_binary(text) and is_list(to) do
    to = for "" <> _ = handle <- to, do: String.trim_leading(handle, "@")

    case UUID.cast_text(mid) do
      {:ok, mid} ->
        if Enum.any?(to, &(&1 in closed)),
          do: {:error, "This link may not wake one of these members, so nothing was written."},
          else: posted(Swarms.post(Workers.owner(), swarm.id, text, to, id: mid))

      :error ->
        {:error, "Ontic could not read that post."}
    end
  end

  defp do_act("post", _swarm, _closed, _params), do: {:error, "Ontic could not read that post."}

  defp do_act(_does, _swarm, [_ | _], _params),
    do: {:error, "This link may not reach every member. Do this on the machine of the board."}

  defp do_act("stop", %{status: :running, id: id}, [], _params) do
    with {:ok, _stopped} <- Swarms.stop(Workers.owner(), id), do: {:ok, %{"outcome" => "stopped"}}
  end

  defp do_act("stop", swarm, [], _params), do: {:error, "This swarm is already #{swarm.status}."}

  defp do_act("delete", swarm, [], _params) do
    with :ok <- Swarms.delete(Workers.owner(), swarm.id), do: {:ok, %{"outcome" => "deleted"}}
  end

  defp posted({:ok, %{note: note}}), do: {:ok, %{"note" => note}}
  defp posted({:error, words}), do: {:error, words}

  @doc "The JSON entries among `entries` that carry a swarm, by its id."
  @spec cards([map()]) :: %{String.t() => map()}
  def cards(entries),
    do: for(%{"swarm" => %{"id" => id}} = entry <- entries, into: %{}, do: {id, entry})

  @doc "The `cards/1` as they are now for a link that serves `only`, those of deleted swarms as nil."
  @spec again(%{String.t() => map()}, Scope.reach()) :: %{String.t() => map() | nil}
  def again(cards, only) do
    Map.new(cards, fn {id, entry} ->
      json = json(id, only)
      {id, json && %{entry | "swarm" => json}}
    end)
  end

  @doc "Whether the worker `ref` is a member of one of the `cards/1`."
  @spec member?(%{String.t() => map()}, String.t()) :: boolean()
  def member?(cards, ref) do
    Enum.any?(cards, fn {_id, %{"swarm" => %{"members" => members}}} ->
      Enum.any?(members, &(&1["ref"] == ref))
    end)
  end

  ## The machine the owner looks from

  @doc "The swarm that `instance` sent, as `OnticWeb.ThreadLive.Swarm.view/1` has one, or nil."
  @spec decode(term(), String.t()) :: map() | nil
  def decode(%{"id" => id, "goal" => goal, "members" => members} = json, instance)
      when is_binary(goal) and is_list(members) do
    with {:ok, id} <- Ontic.UUID.cast_text(id),
         status when status != nil <- atom(json["status"], @statuses) do
      %{
        id: id,
        goal: goal,
        status: status,
        members: for(%{"handle" => "" <> _} = m <- members, do: member(m, instance)),
        newest: newest(json["newest"]),
        home: home(json["home"], instance)
      }
    else
      _unreadable -> nil
    end
  end

  def decode(_none, _instance), do: nil

  defp member(json, instance) do
    machine = text(json["machine"])
    ref = text(json["ref"])

    %{
      handle: json["handle"],
      # One that only starts is sent as such, and one without a title is not for this link.
      title: text(json["title"]) || ref || "Another agent",
      path: path(ref, machine || instance, instance),
      # That machine sends its handle and state alone, and lets nobody here stop it.
      closed?: not is_map_key(json, "title"),
      harness: atom(json["harness"], @harnesses),
      ref: ref,
      machine: machine,
      presence: atom(json["presence"], @presences) || :unknown
    }
  end

  # A member on a machine that is not linked here, or one that only starts, has no page here.
  defp path(nil, _machine, _instance), do: nil

  defp path(ref, machine, instance) do
    cond do
      machine == Instances.name() ->
        "/chat/" <> ref

      machine == instance or linked?(machine) ->
        Fleet.Remote.thread_path(machine, ref)

      true ->
        nil
    end
  end

  # The board of a swarm that began on yet another machine is there.
  defp home(%{"machine" => "" <> _ = machine} = json, instance),
    do: %{machine: machine, path: path(text(json["thread"]), machine, instance)}

  defp home(_here, _instance), do: nil

  defp newest(%{"text" => text} = json) when is_binary(text) do
    from = from(json)
    from && %{from: from, text: text}
  end

  defp newest(_none), do: nil

  defp from(json), do: atom(json["by"], [:owner, :ontic]) || text(json["handle"])

  @doc "`swarm` with what `instance` says of its workers in this list: their marks and whether Peek reads them."
  @spec with_workers(map() | nil, String.t(), atom()) :: map() | nil
  def with_workers(nil, _instance, _focus), do: nil

  def with_workers(swarm, instance, focus) do
    members =
      for m <- swarm.members do
        worker = m.ref && Fleet.Remote.worker(m.machine || instance, m.ref)
        worker = if worker && Fleet.Remote.in_focus?(worker.domain, focus), do: worker

        Map.merge(m, %{
          mark: (worker && worker.mark) || Icon.mark_for(%Worker{}),
          peek?: m.machine == nil and worker != nil and worker[:peek?] == true and !worker.down
        })
      end

    %{swarm | members: members}
  end

  @doc "The first and the last number among the posts that `board_json/4` read, or nil for none."
  @spec read(map()) :: {pos_integer(), pos_integer()} | nil
  def read(%{"first" => first, "last" => last}) when is_integer(first) and is_integer(last),
    do: {first, last}

  def read(_none), do: nil

  @doc "The posts that `instance` sent, as the board draws them."
  @spec posts(term(), String.t()) :: [map()]
  def posts(json, instance) do
    for %{"n" => n, "text" => text} = post <- List.wrap(json),
        is_integer(n) and is_binary(text),
        from = from(post) do
      Swarm.parts(%{
        n: n,
        from: from,
        to: post["to"] |> List.wrap() |> Enum.filter(&is_binary/1),
        text: text,
        at: time(post["at"]) || DateTime.utc_now(),
        shows: post["shows"] |> List.wrap() |> Enum.flat_map(&show(&1, instance))
      })
    end
  end

  defp show(%{"kind" => "image"} = json, instance), do: image(json, instance)

  defp show(%{"kind" => "change"} = json, _instance),
    do: for(file <- RemoteDiff.file(json), do: Map.put(file, :kind, :change))

  defp show(_unreadable, _instance), do: []

  # A picture comes through the machine that has it, so one on a machine unknown here is left out.
  defp image(%{"id" => "" <> _ = id, "mime" => "image/" <> _ = mime} = json, instance) do
    machine = text(json["machine"]) || instance
    here? = machine == Instances.name()

    if id =~ ~r/\A[\w.-]+\z/ and (here? or machine == instance or linked?(machine)) do
      [
        %{
          kind: :image,
          id: id,
          name: text(json["name"]) || "picture",
          mime: mime,
          width: size(json["width"]),
          height: size(json["height"]),
          machine: if(!here?, do: machine)
        }
      ]
    else
      []
    end
  end

  defp image(_unreadable, _instance), do: []

  defp size(n), do: if(is_integer(n) and n > 0, do: n)
  defp linked?(machine), do: match?(%{enabled: true}, Fleet.Store.get(machine))

  @doc "What `found_json/3` of `instance` said, as `OnticWeb.ThreadLive.Swarm.found/1` has it."
  @spec found(map(), String.t()) :: map()
  def found(json, instance) do
    rows = fn key -> for %{"handle" => "" <> _} = row <- List.wrap(json[key]), do: row end

    %{
      changes:
        for row <- rows.("changes") do
          files = row["files"] |> List.wrap() |> Enum.flat_map(&RemoteDiff.file/1)
          %{handle: row["handle"], branch: text(row["branch"]), files: files}
        end,
      unread:
        for(row <- rows.("unread"), do: %{handle: row["handle"], unread: text(row["machine"])}),
      failed:
        for row <- rows.("failed") do
          why = atom(row["why"], [:slow, :crash]) || text(row["why"]) || :crash
          # Ask Operator would ask the one of this machine, which knows nothing of it.
          %{handle: row["handle"], why: why, failure: nil}
        end,
      images:
        for row <- rows.("images") do
          shown =
            for json <- List.wrap(row["shown"]),
                image <- image(json, instance),
                do: Map.put(image, :instance, image.machine)

          {row["handle"], %{shown: shown, made: made(row["made"], instance)}}
        end
    }
  end

  defp made(json, instance) do
    for %{"key" => "n-" <> _ = key} = image <- List.wrap(json), key =~ ~r/\A[\w-]+\z/ do
      name = URI.encode(instance, &URI.char_unreserved?/1)
      %{href: "/instances/#{name}/files/artifacts/#{key}", name: text(image["name"]) || "Picture"}
    end
  end

  @doc "What `lines_json/4` said: the lines, or one sentence."
  @spec lines(map()) :: map() | String.t()
  def lines(%{"lines" => lines} = json) when is_list(lines),
    do: %{lines: Enum.flat_map(lines, &RemoteDiff.line/1), cut: size(json["cut"]) || 0}

  def lines(json), do: text(json["words"]) || "Ontic could not read what it sent."

  defp time(word) when is_binary(word) do
    case DateTime.from_iso8601(word) do
      {:ok, at, _offset} -> at
      _other -> nil
    end
  end

  defp time(_none), do: nil

  defp atom(word, known), do: Enum.find(known, &(Atom.to_string(&1) == word))

  defp text("" <> _ = word) when word != "", do: word
  defp text(_none), do: nil
end
