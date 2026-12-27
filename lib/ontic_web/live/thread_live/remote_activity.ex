defmodule OnticWeb.ThreadLive.RemoteActivity do
  @moduledoc """
  Activity of a thread on another of the owner's machines
  (ontic.web.threads.req.remote_activity), both ends of it.

  The machine that runs the thread answers one turn at a time (`turn/2`): the
  words of its calls as `Ontic.Activity` wrote them, its subagents and its
  sources, never a call's input or output. A call's own record comes when the
  owner opens it (`call/2`). The machine the owner looks from turns both back
  into what `OnticWeb.ThreadComponents.evidence_drawer/1` draws for a thread of
  its own.
  """

  alias Ontic.Runtime
  alias Ontic.Runtime.Session, as: Live
  alias OnticWeb.ThreadLive.{Entries, Remote, Thread}

  # How many pages of a thread's history a turn is looked for in.
  @windows 60
  @output_max 256 * 1024

  @texts ~w(call_id name tool verb running clause many icon target prep said head hint error
            script_id service file)a
  @numbers ~w(files adds dels)a
  @flags ~w(shell? script? write? mono? created? plumbing?)a
  @statuses ~w(running completed failed denied stopped waiting held)a

  @work_texts ~w(work_id name agent_type call_id summary)a
  @work_numbers ~w(tool_uses tokens duration_ms)a

  ## The machine that runs the thread

  @doc "The turn `run_id` of `thread`, or the running or newest one for nil, as JSON."
  @spec turn(Thread.t(), String.t() | nil) :: map() | nil
  def turn(%Thread{} = thread, run_id) do
    find(thread, Runtime.lookup(thread.key), run_id, nil, @windows)
  end

  defp find(_thread, _id, _run_id, _window, 0), do: nil

  defp find(thread, id, run_id, window, left) do
    {runs, cursor} = Remote.runs(thread, id, window)

    run =
      if run_id,
        do: Enum.find(runs, &(&1.id == run_id)),
        else: runs |> Enum.reverse() |> Enum.find(&Entries.tally/1)

    cond do
      run -> run_json(run)
      cursor -> find(thread, id, run_id, cursor, left - 1)
      true -> nil
    end
  end

  @doc "The call `call_id` of `thread` with what it was asked and what came back, as JSON."
  @spec call(Thread.t(), String.t()) :: map() | nil
  def call(%Thread{} = thread, call_id) do
    id = Runtime.lookup(thread.key)

    with nil <- id && Live.call_detail(id, call_id),
         %{} = session <- Remote.session(thread, id),
         %{} = tool <- Thread.stored_call(session, call_id) do
      raw_json(Entries.stored_raw(tool))
    else
      %{name: _} = raw -> raw_json(raw)
      _none -> nil
    end
  end

  defp raw_json(raw) do
    output = if is_binary(raw[:output]), do: raw.output, else: ""

    %{
      "name" => raw.name,
      "input" => raw[:input],
      "output" => String.byte_slice(output, 0, @output_max),
      "truncated" => raw[:truncated?] == true or byte_size(output) > @output_max,
      "status" => raw[:status],
      "started_at" => raw[:started_at],
      "ended_at" => raw[:ended_at]
    }
  end

  @doc false
  def run_json(run) do
    %{
      "id" => run.id,
      "at" => run.at,
      "since" => run[:since],
      "done" => run[:done?] != false,
      "calls" => run |> Entries.visible_calls() |> Enum.map(&call_json/1),
      "subagents" => for(item <- run[:subagents] || [], do: work_json(item)),
      "sources" => for(item <- run[:evidence] || [], do: Map.take(item, [:ref, :what]))
    }
  end

  defp call_json(call) do
    call
    |> Map.take(
      @texts ++ @numbers ++ @flags ++ [:family, :status, :started_at, :ended_at, :paths]
    )
    |> Map.put(:key, :erlang.phash2(call.key))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp work_json(item),
    do: Map.take(item, @work_texts ++ @work_numbers ++ [:status, :started_at, :ended_at])

  ## The machine the owner looks from

  @doc "A turn the other machine sent, as the drawer draws it."
  @spec run(map()) :: map()
  def run(%{"id" => id} = json) do
    %{
      id: id,
      type: :run,
      at: time(json["at"]),
      since: time(json["since"]),
      done?: json["done"] != false,
      calls: for(%{"call_id" => _} = call <- list(json["calls"]), do: call_words(call)),
      subagents: for(%{"work_id" => _} = item <- list(json["subagents"]), do: work(item)),
      evidence:
        for(
          %{"ref" => ref} = item when is_binary(ref) <- list(json["sources"]),
          do: %{ref: ref, what: text(item["what"])}
        )
    }
  end

  @doc "A call's record the other machine sent, as the call detail reads it."
  @spec raw(map()) :: map()
  def raw(json) do
    %{
      name: text(json["name"]) || "",
      input: if(is_map(json["input"]), do: json["input"]),
      output: text(json["output"]) || "",
      status: status(json["status"]),
      started_at: time(json["started_at"]),
      ended_at: time(json["ended_at"]),
      truncated?: json["truncated"] == true
    }
  end

  defp call_words(json) do
    %{verb: "", running: "", clause: "", many: ""}
    |> Map.merge(fields(json, @texts, &text/1))
    |> Map.merge(fields(json, @numbers, &number/1))
    |> Map.merge(Map.new(@flags, &{&1, json[Atom.to_string(&1)] == true}))
    |> Map.merge(
      case for(path <- list(json["paths"]), is_binary(path), do: path) do
        [] -> %{}
        paths -> %{paths: paths}
      end
    )
    |> Map.merge(%{
      key: json["key"],
      family: family(json["family"]),
      icon: icon(json["icon"]),
      status: status(json["status"]),
      started_at: time(json["started_at"]),
      ended_at: time(json["ended_at"])
    })
  end

  defp work(json) do
    empty = Map.new(@work_texts ++ @work_numbers, &{&1, nil})

    empty
    |> Map.merge(fields(json, @work_texts, &text/1))
    |> Map.merge(fields(json, @work_numbers, &number/1))
    |> Map.merge(%{
      status: status(json["status"]),
      started_at: time(json["started_at"]),
      ended_at: time(json["ended_at"])
    })
  end

  defp fields(json, keys, read) do
    for key <- keys,
        value = read.(json[Atom.to_string(key)]),
        value not in [nil, false],
        into: %{},
        do: {key, value}
  end

  defp status(value), do: Enum.find(@statuses, :completed, &(Atom.to_string(&1) == value))

  # Only an edit's clause counts in its own way.
  defp family("edit"), do: :edit
  defp family(_other), do: :other

  defp icon("hero-" <> _ = icon), do: icon
  defp icon(_none), do: "hero-wrench-micro"

  defp list(value), do: if(is_list(value), do: value, else: [])
  defp text(value), do: if(is_binary(value), do: value)
  defp number(value), do: if(is_integer(value), do: value)

  defp time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp time(_none), do: nil
end
