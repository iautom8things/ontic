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

  @tag spec: "ontic.web.shell.req.linked_starters"
  test "a starter on another linked machine is found by its id, never by a machine's name alone" do
    row = fn machine, key, session -> %{instance: machine, peer_key: key, session_id: session} end
    thread = "thread:" <> Ecto.UUID.generate()

    under = fn by, rows ->
      by = Map.merge(%{machine: "far", conversation: nil, session: nil}, by)
      worker = Map.merge(row.("annex", "worker:x-1", nil), %{ref: "x-1", started_by_remote: by})
      Starters.among([worker | rows])[{"annex", "x-1"}]
    end

    lead = row.("cedar", thread, "s-1")
    assert under.(%{conversation: thread}, [lead]) == "cedar:" <> thread
    # A start of an older Ontic names the session, which counts while the lead runs in it.
    assert under.(%{session: "s-1"}, [lead]) == "cedar:" <> thread
    assert under.(%{session: "s-0"}, [lead]) == nil
    # Nobody linked lists it, so it can be this machine's own.
    assert under.(%{conversation: thread}, []) == thread

    twins = [lead, row.("far", thread, "s-2")]
    assert under.(%{conversation: thread}, twins) == "far:" <> thread
    assert under.(%{conversation: thread, machine: "gone"}, twins) == nil

    for bad <- [nil, 7, "thread:1", "cedar:" <> thread, thread <> "\n"],
        do: assert(Starters.cast(bad) == nil)
  end

  @tag spec: "ontic.web.shell.req.linked_starters"
  test "a start under a work key names a conversation in work, on any login, and no other",
       %{pm: pm, triage: triage} do
    {:ok, thread} = Ontic.Threads.create(triage, %{title: "Lead"}, by: :owner)
    lead = %{thread_id: thread.id, project_id: triage.id}

    for login <- ["work", "personal"] do
      session = ToolsHelpers.session!(pm, Map.put(lead, :profile, login))
      assert Starters.conversation(session, :work) == "thread:" <> thread.id
    end

    {:ok, own} = Ontic.Threads.create_standalone(%{title: "Mine", profile: "personal"})

    session =
      ToolsHelpers.session!(Agents.get("plain"), %{thread_id: own.id, profile: "personal"})

    assert Starters.conversation(session, :work) == nil
    assert Starters.conversation(session, :personal) == "thread:" <> own.id
  end
end
