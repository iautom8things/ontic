defmodule Ontic.Instances.Switches do
  @moduledoc """
  The switches of terminals on this machine's card on /instances, as `Ontic.Tools.Machine` reads
  and sets them (ontic.tools.machine_switches): Terminals, and Allow terminals here in its own list
  of links. It asks no other machine anything, and who may call it is asked before.
  """
  alias Ontic.Fleet.Links
  alias Ontic.{Instances, Ledger, Terminals}
  alias Ontic.Safety.AskFirst

  @switches ~w(terminals allow_terminals)

  @doc """
  Sets what `args` names, and answers what changed and how all stand, or only the latter when they
  name nothing. `domain` is the one whose links the caller sees, or nil for both.
  """
  @spec run(map(), Ledger.actor(), :work | :personal | nil) :: {:ok, map()} | {:error, String.t()}
  def run(args, actor, domain) do
    with {:ok, peers} <- peers(domain),
         {:ok, wanted} <- wanted(args),
         {:ok, peer} <- peer(args, wanted, peers),
         {:ok, changed} <- set_all(wanted, peer, actor),
         {:ok, peers} <- peers(domain) do
      {:ok, Map.put(stand(peers), :changed, changed)}
    end
  end

  defp wanted(args) do
    wanted = for key <- @switches, (on? = args[key]) != nil, do: {key, on?}

    case Enum.find(wanted, fn {_key, on?} -> not is_boolean(on?) end) do
      nil -> {:ok, wanted}
      {key, _other} -> {:error, "#{key} takes true or false. Nothing was changed."}
    end
  end

  defp peers(domain) do
    case Instances.read_peers() do
      {:ok, %{peers: peers}} ->
        {:ok, Enum.filter(peers, &(domain == nil or domain in &1.allowed_domains))}

      {:error, why} ->
        {:error, "The list of linked machines #{why}."}
    end
  end

  defp peer(args, wanted, peers) do
    name = if is_binary(args["link"]), do: String.trim(args["link"])

    cond do
      peer = Enum.find(peers, &(&1.name == name)) ->
        {:ok, peer}

      name != nil ->
        {:error, "#{Instances.name()} has no link to #{name}. Nothing was changed."}

      List.keymember?(wanted, "allow_terminals", 0) ->
        {:error, "Name the linked machine in link. Nothing was changed."}

      true ->
        {:ok, nil}
    end
  end

  # All is checked before the first change, as far as it can be known.
  defp set_all(wanted, peer, actor) do
    with :ok <- each(wanted, &check(&1, peer)) do
      Enum.reduce_while(wanted, {:ok, []}, fn {key, on?} = switch, {:ok, changed} ->
        if on? == now(key, peer) do
          {:cont, {:ok, changed}}
        else
          case set(switch, peer, actor) do
            :ok -> {:cont, {:ok, changed ++ [words(switch, peer)]}}
            {:error, why} -> {:halt, {:error, failed(key, why, changed)}}
          end
        end
      end)
    end
  end

  defp each(wanted, check) do
    Enum.find_value(wanted, :ok, fn switch -> with :ok <- check.(switch), do: nil end)
  end

  # A terminal reaches everything the owner's account can, so it goes around Ask first.
  # copy: agent
  defp check({key, true}, peer) do
    if AskFirst.starts_free?() or now(key, peer),
      do: new_right(key, peer),
      else:
        {:error,
         "No agent turns terminals on while an agent that asks may start none that runs free. Only the owner does: on #{Instances.name()} under Settings, Instances. Nothing was changed."}
  end

  defp check(_switch, _peer), do: :ok

  defp new_right("allow_terminals", peer) do
    if Instances.runs_here?(peer) or now("allow_terminals", peer),
      do: :ok,
      else:
        {:error,
         "#{peer.name} may not start work on #{Instances.name()} and does not manage it, so terminals there would be a new right. Only the owner gives it: on #{Instances.name()} under Settings, Instances, #{peer.name}, Change this link, Allow terminals here. Nothing was changed."}
  end

  defp new_right(_terminals, _peer), do: :ok

  defp now("terminals", _peer), do: Terminals.on?()
  defp now("allow_terminals", peer), do: Instances.may_terminal_here?(peer.name)

  defp set({"terminals", on?}, _peer, actor), do: Terminals.switch(actor, on?)

  # A yes takes the owner's off away and stores none of its own, so the terminals go with the
  # right to start work. The link stands in a file, so the history gets a change that says it.
  defp set({"allow_terminals", on?} = switch, peer, actor) do
    write = fn -> Links.set_terminals(peer.name, if(on?, do: nil, else: false)) end
    nothing_more = fn _change -> {:ok, nil} end

    with {:ok, _change} <-
           Ledger.transact(actor, words(switch, peer), nothing_more,
             before: write,
             screen_reason: false
           ),
         do: :ok
  end

  defp failed(key, why, changed) do
    why = if is_binary(why), do: why, else: "Ontic could not save #{key}. Try again."
    if changed == [], do: why, else: "#{why} Before that: #{Enum.join(changed, " ")}"
  end

  defp words({"terminals", on?}, _peer), do: "Terminals on #{Instances.name()}: #{on(on?)}."

  defp words({"allow_terminals", on?}, peer),
    do: "Terminals of #{Instances.name()} from #{peer.name}: #{on(on?)}."

  defp on(true), do: "on"
  defp on(false), do: "off"

  defp stand(peers) do
    %{
      machine: Instances.name(),
      terminals: now("terminals", nil),
      links:
        for(
          peer <- peers,
          do: %{link: peer.name, allow_terminals: now("allow_terminals", peer)}
        )
    }
  end
end
