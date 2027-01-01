defmodule Ontic.Tools.Machine do
  @moduledoc """
  The switches of terminals on a machine's card on /instances, for the agents who set up a machine when the
  owner asks (ontic.tools.machine_switches): the lead of a project, the chief of staff and the
  Operator. `Ontic.Instances.Switches` does it, since no tool reaches into the fleet
  (ontic.tools.agent_key_only).

  With `instance` the call goes to that machine (`Ontic.Tools.Status.Elsewhere.act/5`), which
  does it only for a link that manages it. It sets nothing else of a machine or a link: no key, no
  domain, no new link, and no end of a machine.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Cards.Act
  alias Ontic.Instances.Switches
  alias Ontic.{Instances, Ledger, Operator}
  alias Ontic.Tools.Context
  alias Ontic.Tools.Status.Elsewhere

  @impl Ontic.Tools
  def tools do
    owner = Ontic.Identity.display_name()

    [
      tool(
        "machine.switches",
        "Read the switches for terminals of a machine on Instances, and set them only when #{owner} asked for it. Without a switch it reads and changes nothing. terminals is the machine's own. allow_terminals is of its link to another machine, which link names. The answer says what changed and how they stand now. #{owner} sees the change in the history with your name.",
        %{
          "instance" =>
            str(
              "The machine whose switches these are, by its peers.json name, when not this one. It has to let this one manage it."
            ),
          "terminals" => bool("Whether the machine has terminals in its threads."),
          "link" =>
            str(
              "The linked machine that allow_terminals is for, by the name that links in the answer gives."
            ),
          "allow_terminals" =>
            bool("Whether #{owner} may use the terminals of this machine from the linked one.")
        }
      )
    ]
  end

  @doc "Whether the session of `ctx` has this tool."
  @spec may?(Context.t()) :: boolean()
  def may?(%Context{session: %{kind: :chat}, agent: agent} = ctx) do
    (agent.slug == "chief-of-staff" and agent.project_id == nil) or Act.leads?(ctx) or
      match?(%{id: id} when id == agent.id, Operator.agent())
  end

  def may?(_ctx), do: false

  @impl Ontic.Tools
  def call("machine.switches", args, ctx) do
    if may?(ctx) do
      Elsewhere.act("machine.switches", args, ctx, "switches", fn ->
        Switches.run(args, ctx.actor, if(Context.work?(ctx), do: :work))
      end)
    else
      {:error,
       "Only the lead of a project, the chief of staff and the Operator set the switches of a machine."}
    end
  end

  @doc """
  The same for an agent on the linked machine that `actor` names. `domain` is the one that it sees
  here, or nil for both.
  """
  @spec for_link(map(), Ledger.actor(), :work | :personal | nil) ::
          {:ok, map()} | {:error, String.t()}
  def for_link(args, {:remote_agent, peer, _agent, _session, _domain} = actor, domain) do
    if Instances.whole_machine?(peer),
      do: Switches.run(args, actor, domain),
      else:
        {:error,
         "#{Instances.name()} does not let #{peer} manage it. The owner can allow it in #{Instances.name()}'s link to #{peer}."}
  end
end
