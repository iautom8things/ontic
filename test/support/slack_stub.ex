defmodule Ontic.SlackStub do
  @moduledoc """
  mcpd with one mount of a made-up Slack, for tests of its adapter. `put!/1` says what stands in
  it. It pages, sorts and leaves out as Slack does, and refuses parameters mcpd does not take.
  """
  @behaviour Ontic.Mcpd.Client

  @team "T0NORTHSTAR"

  @people %{
    "U0ROBIN" => %{"name" => "robin", "team_id" => @team},
    "U0SAM" => %{"name" => "sam", "team_id" => @team},
    "U0GUEST" => %{"name" => "gale", "team_id" => @team, "is_restricted" => true},
    "U0OTHER" => %{"name" => "eve", "team_id" => "T0ELSEWHERE"},
    "U0BOT" => %{"name" => "pager", "team_id" => @team, "is_bot" => true}
  }

  @channels [
    %{"id" => "C0RELEASE", "name" => "release-ops", "is_member" => true},
    %{"id" => "C0BILLING", "name" => "billing", "is_member" => true},
    %{"id" => "C0LOBBY", "name" => "lobby", "is_member" => false},
    %{"id" => "G0GROUP", "name" => "mpdm-robin--sam-1", "is_mpim" => true, "is_member" => true}
  ]

  @doc """
  Puts it in place of mcpd. `messages` holds a list for each channel id, `gone` the ids Slack
  refuses, `direct` the ids of conversations with a person, `limit` how many reads it answers before it asks for a pause, and `state` how its login is.
  """
  def put!(state) do
    Ontic.TestEnv.put(Ontic.Mcpd.Client, impl: __MODULE__)
    asked = :counters.new(1, [])
    Ontic.TestEnv.put(__MODULE__, Enum.into(state, %{test: self(), asked: asked, page: 200}))
  end

  def ts(at), do: "#{DateTime.to_unix(at)}.000100"

  @doc "A message of Sam's, the first of its thread unless `thread_ts` says otherwise."
  def message(at, attrs \\ %{}),
    do: Map.merge(%{"ts" => ts(at), "user" => "U0SAM", "text" => "checkout-api is slow"}, attrs)

  @impl true
  def events_probe(opts) do
    send(Ontic.Env.fetch!(__MODULE__).test, {:probed, opts[:mount]})

    {:ok,
     %{
       "mounts" => [
         %{
           "mount" => "slack",
           "provider" => "slack",
           "state" => Ontic.Env.fetch!(__MODULE__)[:state] || "ready",
           "tenant_id" => @team,
           "principal_id" => "U0ROBIN"
         }
       ]
     }}
  end

  @impl true
  def events_read(%{"mount" => "slack", "operation" => operation, "params" => params}, _opts) do
    state = Ontic.Env.fetch!(__MODULE__)
    send(state.test, {:asked, operation, params})
    :counters.add(state.asked, 1, 1)

    cond do
      state[:answer] ->
        state.answer

      :counters.get(state.asked, 1) > (state[:limit] || 1_000) ->
        {:error, {:wait, 30, "slow down"}}

      params["channel"] in (state[:gone] || []) ->
        {:error, {:refused, "not_found", "Not there."}}

      true ->
        answer(operation, params, state)
    end
  end

  defp answer("conversations_list", %{"types" => types} = params, state) do
    direct = for id <- state[:direct] || [], do: %{"id" => id, "is_im" => true}

    (@channels ++ direct)
    |> Enum.filter(&(type(&1) in types))
    |> page(params, state)
  end

  defp answer("user_info", %{"user" => user}, state) do
    case @people[user] do
      nil -> {:error, {:refused, "not_found", "Not there."}}
      person -> page([Map.put(person, "id", user)], %{}, state)
    end
  end

  # Slack names no reply here but one that was sent to the channel too, and the newest comes first.
  defp answer("conversations_history", params, state) do
    all = messages(state, params)

    all
    |> Enum.filter(&(&1["thread_ts"] in [nil, &1["ts"]] or &1["subtype"] == "thread_broadcast"))
    |> Enum.map(fn message ->
      replies = for reply <- all, reply["thread_ts"] == message["ts"], do: reply["ts"]
      Map.put(message, "latest_reply", Enum.max(replies, fn -> nil end))
    end)
    |> Enum.sort_by(& &1["ts"], :desc)
    |> page(params, state)
  end

  # The first message of the thread comes with every page, whatever `oldest` says.
  defp answer("conversations_replies", %{"ts" => thread, "oldest" => oldest} = params, state) do
    all = messages(state, params)
    first = Enum.filter(all, &(&1["ts"] == thread))
    replies = for reply <- all, reply["thread_ts"] == thread, reply["ts"] > oldest, do: reply

    with {:ok, page} <- replies |> Enum.sort_by(& &1["ts"]) |> page(params, state),
         do: {:ok, Map.update!(page, "items", &(first ++ &1))}
  end

  defp type(%{"is_im" => true}), do: "im"
  defp type(%{"is_mpim" => true}), do: "mpim"
  defp type(_channel), do: "public_channel"

  defp messages(state, %{"channel" => id}), do: state[:messages][id] || []

  defp page(items, params, state) do
    from = String.to_integer(params["cursor"] || "0")
    more? = length(items) > from + state.page

    {:ok,
     %{
       "tenant_id" => @team,
       "items" => Enum.slice(items, from, state.page),
       "next_cursor" => if(more?, do: to_string(from + state.page)),
       "has_more" => more?
     }}
  end

  @off {:error, {:failing, "This mcpd only reads events."}}

  @impl true
  def call_tool(_, _, _, _), do: @off
  @impl true
  def submit(_, _, _, _, _), do: @off
  @impl true
  def list_cards(_), do: @off
  @impl true
  def decide(_, _), do: @off
  @impl true
  def outcome(_, _), do: @off
  @impl true
  def close_session(_, _, _), do: @off
  @impl true
  def reconcile_sessions(_, _), do: @off
end
