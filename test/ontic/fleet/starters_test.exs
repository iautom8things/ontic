defmodule Ontic.Fleet.StartersTest do
  # Under which row a worker on a linked machine stands (ontic.web.shell).
  use Ontic.DataCase, async: true

  @moduletag :projects

  alias Ontic.Fleet.{RemoteNotify, Starters}
  alias Ontic.Swarms.{Member, Swarm}
  alias Ontic.{Agents, Repo, ToolsHelpers}

  setup do
    ToolsHelpers.clean_secrets(%{})
    Map.take(ToolsHelpers.seed!(), [:pm, :triage])
  end

  defp watch!(ref, starter, attrs \\ []) do
    %RemoteNotify{
      peer: "annex",
      ticket_ref: ref,
      starter_session_id: starter.id,
      starter_agent_id: starter.agent_id,
      starter_thread_id: starter.thread_id
    }
    |> struct!(attrs)
    |> Repo.insert!()
  end

  defp swarm!(ref, coordinator) do
    swarm = Repo.insert!(%Swarm{goal: "prices", domain: :work})

    for {handle, role, target} <- [
          {"lead", :coordinator, coordinator},
          {"far", :author, %{target_type: :worker, target_id: ref, peer: "annex"}}
        ],
        do: Repo.insert!(struct!(%Member{swarm_id: swarm.id, handle: handle, role: role}, target))
  end

  @tag spec: ["ontic.web.shell.req.swarm_rows", "ontic.web.shell.req.rail_tree"]
  test "a worker on a linked machine stands under who started it here, whatever its round",
       %{pm: pm, triage: triage} do
    [thread, other] =
      for title <- ~w(one two) do
        {:ok, thread} = Ontic.Threads.create(triage, %{title: title}, by: :owner)
        thread.id
      end

    chat = ToolsHelpers.session!(pm, %{})
    in_thread = ToolsHelpers.session!(pm, %{thread_id: thread})
    in_other = ToolsHelpers.session!(pm, %{thread_id: other})

    worker =
      ToolsHelpers.session!(Agents.get("worker"), %{kind: :worker, ticket_ref: "here-1"})

    watch!("done", in_thread, status: :notified)
    watch!("quiet", chat, status: :cancelled)
    watch!("nested", worker)
    watch!("gone", chat, status: :cancelled, last_state: "replaced")
    watch!("again", in_thread)
    watch!("again", in_other)
    swarm!("member", %{target_type: :thread, target_id: thread})
    swarm!("moved", %{target_type: :thread, target_id: thread, peer: "cedar"})

    refs = ~w(done quiet nested gone again member moved unknown)

    assert Starters.of([{"cedar", "done"} | Enum.map(refs, &{"annex", &1})]) == %{
             {"annex", "done"} => "thread:" <> thread,
             {"annex", "quiet"} => "chat:" <> pm.id,
             {"annex", "nested"} => "worker:here-1",
             {"annex", "again"} => "thread:" <> other,
             {"annex", "member"} => "thread:" <> thread,
             {"annex", "moved"} => "cedar:thread:" <> thread
           }

    assert Starters.of([]) == %{}
  end
end
