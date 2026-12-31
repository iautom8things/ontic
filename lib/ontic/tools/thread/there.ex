defmodule Ontic.Tools.Thread.There do
  @moduledoc """
  Settles, renames and archives threads that this conversation opened on another machine
  (ontic.tools.threads_there). A key names the machine as `status.threads` or `thread.open` gives
  it: `<machine>/<id>` or `<machine>:thread:<id>`. `Ontic.Threads.Opened` answers there.
  """
  alias Ontic.Fleet.AgentRpc
  alias Ontic.Messages
  alias Ontic.Threads.Starter
  alias Ontic.Tools.Context
  alias Ontic.Tools.Status.Elsewhere

  @away ~r/\A([^\/:\s]+)(?:\/|:(?=thread:))(\S+)\z/

  @doc "The keys of this machine, and those of each other one by its name."
  @spec split([String.t()]) :: {[String.t()], %{String.t() => [String.t()]}}
  def split(keys) do
    keys = Enum.map(keys, &place/1)
    there = for {machine, key} <- keys, do: {machine, key}

    {for(key <- keys, is_binary(key), do: key), Enum.group_by(there, &elem(&1, 0), &elem(&1, 1))}
  end

  defp place(key) do
    case Regex.run(@away, key, capture: :all_but_first) do
      [machine, id] ->
        cond do
          machine == Ontic.Instances.name() -> id
          Messages.linked?(machine) -> {machine, String.replace_prefix(id, "thread:", "")}
          true -> key
        end

      nil ->
        key
    end
  end

  @doc "Runs `action` there on each of `keys`: what changed, and what was left alone with why."
  @spec change(Context.t(), String.t(), String.t(), [String.t()], map()) ::
          {:ok, %{done: [map()], left_alone: [map()]}} | {:error, String.t()}
  def change(ctx, action, instance, keys, args) do
    domain = if Context.work?(ctx), do: :work, else: :personal
    from = %{agent: ctx.agent.slug || ctx.agent.id, session_id: ctx.session.id}

    params = %{
      "action" => action,
      "threads" => keys,
      "title" => args["title"],
      "opener" => Starter.key(ctx.session.id)
    }

    with {:ok, peer} <- AgentRpc.peer(instance),
         {:ok, key} <- Elsewhere.key_domain(domain, peer, "threads") do
      case AgentRpc.request(peer, key, :post, "/threads/change", params, from) do
        {:ok, %{"done" => done, "left_alone" => left}} when is_list(done) and is_list(left) ->
          {:ok,
           %{
             done: Enum.map(done, &named(&1, instance)),
             left_alone: Enum.map(left, &named(&1, instance))
           }}

        {:ok, _other} ->
          {:error, "#{instance} gave no answer that Ontic could read."}

        {:cross_domain, other} ->
          {:error, "The threads on #{instance} are in the #{other} domain."}

        {:error, why} ->
          {:error, why}
      end
    end
  end

  # A key leads there from here.
  defp named(row, instance) do
    row =
      Map.replace_lazy(
        row,
        "thread",
        &(instance <> "/" <> String.replace_prefix(&1, "thread:", ""))
      )

    Map.replace_lazy(row, "key", &(instance <> ":" <> &1))
  end
end
