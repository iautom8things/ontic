defmodule OnticWeb.LinkedTeardown do
  @moduledoc """
  How a temporary machine stands before its end, and the owner's taps on it, for the page there and
  on a linked machine (ontic.web.shell.req.teardown). Both ask with `ask/2`, so both show the same.

  Names of folders, branches and machines cross the link, and no content. They are of both domains,
  so only a link asks that manages this machine and hides nothing of it
  (`OnticWeb.Peer.Scope.manages_all?/1`).
  """
  alias Ontic.Fleet.Copies.{Check, Folders, OutsideDomain, Preparing, Retire, Teardown}
  alias Ontic.Fleet.Protocol
  alias Ontic.Fleet.Store
  alias Ontic.Instances
  alias OnticWeb.LinkedAsk

  @path "/peer/v1/operator/settings/teardown"
  @states [:off, :copying, :would_lose, :safe, :retired]
  @domains [:work, :personal]
  # A page draws no more of them, and the count says the rest.
  @most_names 500

  @typedoc "One line of what it waits for or would lose. `fix` is what the owner can do there."
  @type line :: %{
          id: String.t(),
          words: String.t(),
          names: [String.t()],
          sizes: [non_neg_integer()],
          titles: [String.t() | nil],
          note: String.t() | nil,
          more: non_neg_integer(),
          fix: :push | :pick | :keep | :open | :copy | nil,
          about: String.t() | nil,
          push: :running | String.t() | nil,
          mark: String.t()
        }

  @type t :: %{
          name: String.t(),
          state: :off | :copying | :would_lose | :safe | :retired,
          at: DateTime.t() | nil,
          to: [String.t()],
          left: %{files: non_neg_integer(), bytes: non_neg_integer(), records: non_neg_integer()},
          read: %{done: non_neg_integer(), bytes: non_neg_integer()},
          waits: [line()],
          lost: [line()],
          gone: non_neg_integer(),
          kept: %{
            conversations: non_neg_integer(),
            artifacts: non_neg_integer(),
            facts: non_neg_integer()
          },
          retired: %{by: String.t(), at: DateTime.t()} | nil,
          since: String.t() | nil
        }

  ## The machine that answers

  @doc "How this machine stands."
  @spec answer() :: map()
  def answer(status \\ Teardown.status()) do
    retired = Preparing.retired()

    %{
      "name" => Instances.name(),
      "state" => if(retired, do: :retired, else: status.state),
      "retired" => retired,
      "at" => status.at,
      "to" => status.to,
      "left" => status.left,
      "read" => status.read,
      "waits" => Enum.map(status.waits, &line/1),
      "lost" => Enum.map(status.lost, &line/1),
      "gone" => status.gone,
      "kept" => status.kept
    }
  end

  defp line(group) do
    names = group |> names() |> Enum.uniq()

    %{
      "id" => id(group),
      "words" => group.words,
      "names" => Enum.take(names, @most_names),
      "sizes" => sizes(group),
      "titles" => titles(group),
      "note" => note(group),
      "more" => max(length(names) - @most_names, 0),
      "fix" => fix(group),
      "about" => about(group),
      "push" => group[:push],
      "mark" => mark(group)
    }
  end

  # What the owner agrees to lose: the line, its count, and every name, also those not shown. A
  # branch counts as far as it was seen, so a new commit on it is another loss.
  defp mark(group) do
    commits = for %{commit: "" <> _ = sha, name: name} <- group.items, do: [name, sha]
    text = Jason.encode!([id(group), group.count, Enum.sort(names(group)), Enum.sort(commits)])
    :sha256 |> :crypto.hash(text) |> Base.url_encode64(padding: false)
  end

  # The same thing has the same id, also when its count changes.
  defp id(%{kind: kind, about: about}),
    do: "#{kind}-#{:erlang.phash2({kind, about}) |> Integer.to_string(36) |> String.downcase()}"

  defp names(%{kind: kind, items: items})
       when kind in [:branch, :detached, :changes, :unread, :folder, :folder_name] or
              kind in [:watches, :routines, :subscriptions, :for_others] or
              kind in [:projects, :agents, :changed, :suites],
       do: Enum.map(items, & &1.name)

  # A file by its name, and a conversation by its file's.
  defp names(%{items: items}) do
    for %{path: path, key: key} <- items, do: if(path, do: Path.basename(path), else: key)
  end

  # Beside the names, in their order.
  defp sizes(%{kind: :folder, items: items}),
    do: items |> Enum.take(@most_names) |> Enum.map(& &1.bytes)

  defp sizes(_group), do: []

  defp titles(%{kind: :folder, items: items}),
    do: items |> Enum.take(@most_names) |> Enum.map(& &1.title)

  defp titles(_group), do: []

  # Nothing that the copy leaves out goes unsaid.
  defp note(%{kind: :folder, items: items}) do
    made = items |> Enum.map(& &1.made) |> Enum.sum()
    clones = items |> Enum.map(& &1.clones) |> Enum.sum()

    left =
      if(made > 0, do: [count(made, "folder") <> " such as node_modules or _build"], else: []) ++
        if clones > 0, do: [count(clones, "checkout") <> ", which Ontic checks as Git"], else: []

    if left != [], do: "Not copied: #{Enum.join(left, ", and ")}."
  end

  defp note(_group), do: nil

  defp count(1, what), do: "1 #{what}"
  defp count(n, what), do: "#{n} #{what}s"

  defp fix(%{kind: :branch}), do: :push
  defp fix(%{kind: :folder}), do: :copy
  defp fix(%{kind: :unknown, about: "" <> _}), do: :pick
  defp fix(%{kind: kind}) when kind in [:uncovered, :uncovered_sessions], do: :keep
  defp fix(%{kind: :hold}), do: :open
  defp fix(_group), do: nil

  defp about(%{about: about}) when is_binary(about), do: about
  defp about(%{about: about}) when about in @domains, do: to_string(about)
  defp about(_group), do: nil

  @doc """
  One tap of the owner, here or on the machine `by`.

  `retire` goes by no look from before it: until a later one is done it answers `since`, which
  the next question brings back. Only then, and only when it is safe or the marks of all lines
  that would be lost are in `accept`, this machine is retired. Else the answer says what is new.
  """
  @spec run(map(), String.t() | nil) :: {:ok, map()} | {:error, %{atom() => String.t()}}
  def run(params, by \\ nil)

  def run(%{"set" => "retire"} = params, by) when is_binary(by) do
    since = time(params["since"]) || DateTime.utc_now()
    status = Teardown.status(since)
    answer = answer(status)

    cond do
      answer["state"] == :retired ->
        {:ok, answer}

      status.looking ->
        {:ok, Map.put(answer, "since", since)}

      status.state == :safe or
          (status.state == :would_lose and agreed?(answer, params["accept"])) ->
        :ok = Preparing.retire(by)
        {:ok, answer(status)}

      true ->
        {:ok, answer}
    end
  end

  def run(params, _by), do: tap(params)

  defp agreed?(%{"lost" => lost}, accept), do: Enum.all?(lost, &(&1["mark"] in texts(accept)))

  defp tap(%{"set" => "look"}), do: {:ok, answer()}

  defp tap(%{"set" => "prepare"}) do
    case Preparing.start() do
      :ok -> {:ok, answer()}
      {:error, why} -> {:error, %{base: why}}
    end
  end

  defp tap(%{"set" => "stop"}) do
    :ok = Preparing.stop()
    {:ok, answer()}
  end

  # Only a place that it asks about, as the page showed it.
  defp tap(%{"set" => "pick", "place" => place, "domain" => word}) do
    domain = Enum.find(@domains, &(to_string(&1) == word))
    asked? = Enum.any?(Teardown.status().lost, &(&1.kind == :unknown and &1.about == place))

    if domain && asked? do
      :ok = OutsideDomain.pick!(place, domain)
      {:ok, answer()}
    else
      {:error, %{base: "That changed since. Look at it again."}}
    end
  end

  # Only such folders as it names, and the next look leaves them out of that line.
  defp tap(%{"set" => "folders", "names" => names}) when is_list(names) do
    if Preparing.on?() do
      :ok = Folders.pick!(names)
      :ok = Check.look(DateTime.utc_now())
      {:ok, answer()}
    else
      {:error, %{base: "That changed since. Look at it again."}}
    end
  end

  defp tap(%{"set" => "push", "repo" => repo, "names" => names})
       when is_binary(repo) and is_list(names) do
    :ok = Check.push(repo, names)
    {:ok, answer()}
  end

  defp tap(_params), do: {:error, %{base: "It could not do that. Try again."}}

  ## The machine that asks

  @doc "Sends one tap to `machine`, once, or does it here for nil."
  @spec ask(String.t() | nil, map()) :: {:ok, t()} | {:error, %{atom() => String.t()}}
  def ask(nil, params) do
    with {:ok, answer} <- run(params),
         do: answer |> Jason.encode!() |> Jason.decode!() |> read("This machine")
  end

  def ask(machine, params) do
    if Protocol.knows?(Store.get(machine), :teardown) do
      case LinkedAsk.post(machine, @path, params, wait: :long) do
        {:ok, %{"errors" => %{"base" => "" <> _ = why}}} -> {:error, %{base: why}}
        {:ok, answer} -> answer |> read(machine) |> kept(machine, params)
        {:error, why} -> {:error, %{base: LinkedAsk.undone(machine, why)}}
      end
    else
      {:error, %{base: "#{machine} runs an older Ontic. Update it first."}}
    end
  end

  # The other half of the tap. When it fails, the next tap finds that machine retired and does it.
  defp kept({:ok, %{state: :retired, retired: %{at: at}}} = done, machine, %{"set" => "retire"}) do
    case Retire.keep(machine, at) do
      :ok -> done
      {:error, why} -> {:error, %{base: why}}
    end
  end

  defp kept(answer, _machine, _params), do: answer

  defp read(answer, machine) do
    case parsed(answer) do
      nil -> {:error, %{base: "#{machine} runs another version of Ontic. Update both."}}
      teardown -> {:ok, teardown}
    end
  end

  @doc "What another machine told, or nil when it cannot be read."
  @spec parsed(term()) :: t() | nil
  def parsed(%{"state" => state, "waits" => waits, "lost" => lost} = answer)
      when is_list(waits) and is_list(lost) do
    if state = word(state, @states) do
      %{
        name: text(answer["name"]) || "",
        state: state,
        at: time(answer["at"]),
        to: texts(answer["to"]),
        left: numbers(answer["left"], [:files, :bytes, :records]),
        read: numbers(answer["read"], [:done, :bytes]),
        waits: lines(waits),
        lost: lines(lost),
        gone: number(answer["gone"]),
        kept: numbers(answer["kept"], [:conversations, :artifacts, :facts]),
        retired: retired(answer["retired"]),
        since: text(answer["since"])
      }
    end
  end

  def parsed(_other), do: nil

  defp retired(%{"by" => "" <> _ = by, "at" => at}) do
    if at = time(at), do: %{by: by, at: at}
  end

  defp retired(_none), do: nil

  defp lines(rows) do
    for %{"id" => "" <> _ = id, "words" => "" <> _ = words} = row <- rows,
        id =~ ~r/\A[a-z0-9_-]+\z/ do
      %{
        id: id,
        words: words,
        names: texts(row["names"]),
        sizes: for(n <- List.wrap(row["sizes"]), do: number(n)),
        titles: for(title <- List.wrap(row["titles"]), do: text(title)),
        note: text(row["note"]),
        more: number(row["more"]),
        fix: word(row["fix"], [:push, :pick, :keep, :open, :copy]),
        about: text(row["about"]),
        push: if(row["push"] == "running", do: :running, else: text(row["push"])),
        mark: text(row["mark"]) || ""
      }
    end
  end

  defp numbers(row, keys), do: Map.new(keys, &{&1, number(is_map(row) && row[to_string(&1)])})
  defp number(n) when is_integer(n) and n >= 0, do: n
  defp number(_none), do: 0

  defp word(text, words), do: Enum.find(words, &(to_string(&1) == text))
  defp text(text), do: if(is_binary(text) and text != "", do: text)
  defp texts(list), do: for("" <> _ = text <- List.wrap(list), do: text)

  defp time("" <> _ = text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
