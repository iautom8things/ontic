defmodule Ontic.Cards.Act do
  @moduledoc """
  An answer of a decision card that does the steps itself (ontic.attention.answer_acts).

  An agent picks one of the acts here for an option of `decisions.ask` and names what it is
  about. It writes no command and no act of its own. `offer/2` checks that the agent may offer it
  and adds what the owner reads under the answer, which Ontic writes and the agent cannot. The option keeps
  both, so a linked machine draws the same.

  `check/1` runs at the owner's tap and once more when the time to take it back is over. Then
  `start/1` does it by the code that the page has for it, and `stand/2` says how it goes until it
  ended (`Ontic.Holds.send_answer/2`). An act is started once. When a restart kept it from
  beginning, `stand/2` says that it failed, and the card is open again.

  No act signs in, holds a key, changes what a login or a link may do or what an agent may, or
  deletes anything.
  """
  alias Ontic.Cards.Act
  alias Ontic.Fleet.MachineNames
  alias Ontic.Holds.Hold
  alias Ontic.Projects
  alias Ontic.Projects.Project
  alias Ontic.Tools.Context

  @typedoc "What an option keeps: `do`, what it is about, `line`, `doing`, the words while it runs, and `tap`, the end of `line` that says where to tap it."
  @type t :: %{String.t() => term()}

  @callback offer(args :: map(), Context.t()) :: {:ok, t()} | {:error, String.t()}
  @callback check(t()) :: :ok | {:error, String.t()}
  @doc "Whether the owner tapped where the act can run. `answer` says by whom. Without it, anywhere."
  @callback tapped(t(), answer :: map()) :: :ok | {:error, String.t()}
  @optional_callbacks tapped: 2
  @callback start(t()) :: :ok | {:error, String.t()}
  @doc "How it goes. `answer` holds what a machine that does the steps said (`Ontic.Holds.act_elsewhere/3`)."
  @callback stand(t(), answer :: map()) ::
              :going | {:done, String.t(), path :: String.t()} | {:error, String.t()}
  @doc "Whether what it would do came about some other way, and the words for that."
  @callback done(t()) :: {:done, String.t()} | :open
  @optional_callbacks done: 1

  @acts %{
    "link_board" => Act.LinkBoard,
    "move_thread" => Act.MoveThread,
    "update_machines" => Act.UpdateMachines
  }

  @doc "`act` with `words` at the end of its line, which say where to tap it. A page where it can be tapped leaves them out."
  @spec tap_at(t(), String.t()) :: t()
  def tap_at(act, words),
    do: Map.merge(act, %{"line" => act["line"] <> " " <> words, "tap" => words})

  @doc "The names an agent can pick."
  @spec names() :: [String.t()]
  def names, do: Map.keys(@acts)

  @doc "The options with the act of each one that names one, or why one cannot be offered."
  @spec offer([map()], Context.t()) :: {:ok, [map()]} | {:error, String.t()}
  def offer(options, ctx) do
    Enum.reduce_while(options, {:ok, []}, fn option, {:ok, done} ->
      case offered(option["act"], ctx) do
        {:ok, nil} -> {:cont, {:ok, done ++ [Map.delete(option, "act")]}}
        {:ok, act} -> {:cont, {:ok, done ++ [Map.put(option, "act", act)]}}
        {:error, why} -> {:halt, {:error, "Opened no card. #{why}"}}
      end
    end)
  end

  defp offered(nil, _ctx), do: {:ok, nil}

  defp offered(%{"do" => name} = args, ctx) when is_map_key(@acts, name),
    do: @acts[name].offer(args, ctx)

  defp offered(_other, _ctx),
    do: {:error, "An act of an answer is one of #{Enum.join(names(), ", ")}."}

  @doc "The act of the option of `hold` that `answer` picked, or nil. The owner's own words pick none."
  @spec of(Hold.t(), map() | nil) :: t() | nil
  def of(%Hold{payload: payload}, %{"choice" => choice} = answer)
      when not is_map_key(answer, "own") do
    Enum.find_value(List.wrap(payload["options"]), fn
      %{"label" => ^choice, "act" => %{"do" => name} = act} when is_map_key(@acts, name) -> act
      _option -> nil
    end)
  end

  def of(_hold, _answer), do: nil

  @spec check(t()) :: :ok | {:error, String.t()}
  def check(act), do: module(act).check(act)

  @doc "Whether `answer` was tapped where `act` can run."
  @spec tapped(t(), map()) :: :ok | {:error, String.t()}
  def tapped(act, answer) do
    module = Code.ensure_loaded!(module(act))
    if function_exported?(module, :tapped, 2), do: module.tapped(act, answer), else: :ok
  end

  @doc """
  The machines on which `act` has to be tapped when it cannot be tapped here, or nil. `from` is
  the linked machine of the card, whose names these are, or nil for a card of this one. What
  this machine cannot place may be tapped, and the machine of the card decides.
  """
  @spec elsewhere(t(), String.t() | nil) :: [String.t()] | nil
  def elsewhere(act, from) do
    names = there(act)
    if names != [] and Enum.all?(names, &other?(&1, from)), do: names
  end

  defp there(%{"there" => [_ | _] = names}), do: names
  defp there(%{"there" => true, "machine" => name}), do: [name]
  defp there(_act), do: []

  defp other?(_name, nil), do: true
  defp other?(name, from), do: match?({:linked, _here}, MachineNames.find(name, from))

  @doc """
  Whether all that the answers of `hold` would do came about some other way, and the words for it.
  """
  @spec done(Hold.t()) :: {:done, String.t()} | :open
  def done(%Hold{payload: payload}) do
    acts = for %{"act" => %{"do" => name} = act} <- List.wrap(payload["options"]), do: {name, act}

    Enum.reduce_while(acts, :open, fn {name, act}, _before ->
      with module when module != nil <- @acts[name],
           true <- function_exported?(Code.ensure_loaded!(module), :done, 1),
           {:done, _words} = done <- module.done(act) do
        {:cont, done}
      else
        _open -> {:halt, :open}
      end
    end)
  end

  @spec start(t()) :: :ok | {:error, String.t()}
  def start(act), do: module(act).start(act)

  @spec stand(t(), map()) :: :going | {:done, String.t(), String.t()} | {:error, String.t()}
  def stand(act, answer), do: module(act).stand(act, answer)

  defp module(%{"do" => name}), do: Map.fetch!(@acts, name)

  @doc "Whether the thread of `ctx` leads its project."
  @spec leads?(Context.t()) :: boolean()
  def leads?(%Context{session: %{kind: :chat} = session, agent: agent}) do
    case session.project_id && Projects.get(session.project_id, as: :owner) do
      %Project{lead_thread_id: "" <> id} -> id == session.thread_id
      %Project{lead_agent_id: id} -> id == agent.id
      nil -> false
    end
  end

  def leads?(_ctx), do: false
end
