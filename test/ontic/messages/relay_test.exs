Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Messages.RelayTest do
  # This machine, homebox, started a worker on annex and one on nas, which are not linked
  # to each other, and passes their messages on (ontic.tools.passed_on).
  use Ontic.RuntimeCase, async: true

  @moduletag :tools

  import Ecto.Query, only: [from: 2]
  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 1]

  alias Ontic.{FakeHarness, FleetStub, Instances, Messages, Repo, ToolsHelpers}
  alias Ontic.Fleet.{Outbox, RemoteNotify}
  alias Ontic.Workers.Team

  setup %{seeded: s} do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    link!(%{"annex" => ["work", "personal"], "nas" => ["work"]})
    pm = ToolsHelpers.session!(s.pm)
    {:ok, _} = RemoteNotify.register("annex", "app-1", pm)
    {:ok, _} = RemoteNotify.register("nas", "app-2", pm)
    %{pm: pm, sid: Ecto.UUID.generate()}
  end

  defp link!(machines) do
    entries =
      for {name, domains} <- machines,
          do: %{"name" => name, "ssh_target" => "me@" <> name, "allowed_domains" => domains}

    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!(entries))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp from(machine, sid, ref, to, text, fields \\ %{}) do
    %{
      instance: machine,
      domain: :work,
      message_id: "msg-" <> Ecto.UUID.generate(version: 7),
      to: to,
      text: text,
      via: "messages.send",
      sender_session_id: sid,
      sender_name: "The worker",
      sender_ref: ref
    }
    |> Map.merge(fields)
    |> Messages.receive_remote()
  end

  defp domain!(worker, domain) do
    {:ok, {_change, worker}} =
      Ontic.Ledger.transact({:system, :test}, "Another domain", fn _change ->
        worker |> Ecto.Changeset.change(domain: domain) |> Repo.update()
      end)

    worker
  end

  defp outbox, do: Repo.all(from o in Outbox, order_by: [asc: o.inserted_at])

  @tag spec: "ontic.tools.passed_on"
  test "two workers of one starter write to each other through this machine, and no agent wakes",
       %{
         sid: sid,
         log: log
       } do
    id = "msg-" <> Ecto.UUID.generate()

    for _again <- 1..2 do
      assert {:ok, %{delivery: "passed on", session_id: nil}} =
               from("annex", sid, "app-1", "nas/app-2", "Is the schema pushed?", %{message_id: id})
    end

    assert [row] = outbox()
    assert {row.target_instance, row.target_ref, row.message_id} == {"nas", "app-2", id}

    assert %{
             "sender_name" => "app-1 from annex",
             "sender_session_id" => ^sid,
             "sender_domain" => "work",
             "text" => "Is the schema pushed?"
           } = wire = Outbox.wire(row)

    refute Map.has_key?(wire, "sender_ref")

    # The reply names the session it read, and so does the answer to that.
    there = Ecto.UUID.generate()
    assert {:ok, %{delivery: "passed on"}} = from("nas", there, nil, sid, "Yes.")
    assert {:ok, %{delivery: "passed on"}} = from("annex", sid, "app-1", there, "Thanks.")
    assert [_, back, again] = outbox()
    assert {back.target_instance, back.target_ref, back.body} == {"annex", sid, "Yes."}
    assert back.sender_name == "app-2 from nas"
    assert {again.target_instance, again.target_ref} == {"nas", there}
    assert again.sender_name == "app-1 from annex"

    assert FakeHarness.starts(log) == []
  end

  @tag spec: "ontic.tools.passed_on"
  test "nobody else is passed on, and nothing leaves the domain it came with", %{
    seeded: s,
    sid: sid
  } do
    only = "homebox passes a message on only between two workers that the same agent started"
    assert {:error, ^only <> _} = from("annex", sid, nil, "nas/app-2", "Hi.")
    assert {:error, ^only <> _} = from("annex", sid, "app-9", "nas/app-2", "Hi.")

    {:ok, _} = RemoteNotify.register("nas", "app-3", ToolsHelpers.session!(s.chief))
    assert {:error, ^only <> _} = from("annex", sid, "app-1", "nas/app-3", "Hi.")

    assert {:error, "app-1 is on your own machine." <> _} =
             from("annex", sid, "app-1", "annex/app-1", "Hi.")

    # A machine that is not linked here is a name like any other.
    assert {:error, "No agent or session goes by attic/app-2."} =
             from("annex", sid, "app-1", "attic/app-2", "Hi.")

    link!(%{"annex" => ["work"], "nas" => ["personal"]})

    assert {:error, "nas takes no work messages from homebox."} =
             from("annex", sid, "app-1", "nas/app-2", "Hi.")

    assert outbox() == []

    # Another agent started the ticket again, so its worker there is that one's.
    link!(%{"annex" => ["work"], "nas" => ["work"]})
    {:ok, _} = from("annex", sid, "app-1", "nas/app-2", "Before.")
    {:ok, _} = RemoteNotify.register("nas", "app-2", ToolsHelpers.session!(s.chief))
    assert {:error, ^only <> _} = from("annex", sid, "app-1", "nas/app-2", "Hi.")
    assert {:error, ^only <> _} = from("nas", Ecto.UUID.generate(), "app-3", sid, "Hi.")
    assert [%{body: "Before."}] = outbox()
  end

  @tag spec: "ontic.tools.passed_on"
  test "the sender hears on its own machine when it did not arrive, once", %{sid: sid} do
    {:ok, _} = from("annex", sid, "app-1", "nas/app-2", "One")
    {:ok, _} = from("annex", sid, "app-1", "nas/app-2", "Two")
    [one, two] = outbox()
    Outbox.failed!(one, "app-2 was stopped.", notify: true)
    assert :failed = Messages.remote_cross_domain(two, :personal, "Secret", [:work, :personal])

    assert [_, _, back, other] = outbox()
    assert {back.target_instance, back.target_ref} == {"annex", sid}

    assert back.body ==
             "Your message to app-2 on nas, which homebox passed on, did not arrive: app-2 was stopped."

    assert other.body =~ "It is in the personal domain there."
    assert %{"sender_name" => "Ontic"} = Outbox.wire(back)
    Outbox.failed!(back, "It ended.", notify: true)
    assert length(outbox()) == 4
  end

  @tag spec: "ontic.tools.passed_on"
  test "workers of a personal chat write to each other as work, also when nobody watches them", %{
    seeded: s,
    sid: sid
  } do
    chief = ToolsHelpers.session!(s.chief, domain: :personal)

    for {machine, ref} <- [{"annex", "app-7"}, {"nas", "app-8"}],
        do: {:ok, _} = RemoteNotify.register(machine, ref, chief)

    RemoteNotify.cancel("nas", "app-8")
    assert {:ok, %{delivery: "passed on"}} = from("annex", sid, "app-7", "nas/app-8", "Hi.")
  end

  @tag spec: "ontic.tools.passed_on"
  test "a message that nobody took is told also when a pull finds it first", %{sid: sid} do
    {:ok, _} = from("annex", sid, "app-1", "nas/app-2", "One")
    Repo.update_all(Outbox, set: [expires_at: DateTime.add(DateTime.utc_now(), -1)])
    assert Outbox.pending_for("nas") == []
    assert [_, %{target_instance: "annex", body: body}] = outbox()
    assert body =~ "nobody took it within a day."
  end

  @tag spec: "ontic.tools.passed_on"
  test "a worker's message says which worker sent it, but no personal one under a work key" do
    insert_worker!(%{ticket_ref: "bw-1", repo: "/tmp/x", domain: :work, status: :started})
    worker = "bw-1" |> worker_session!() |> Ecto.Changeset.change(domain: :work) |> Repo.update!()

    row = %Outbox{
      message_id: "msg-1",
      sender_session_id: worker.id,
      sender_agent_id: worker.agent_id,
      sender_domain: :work,
      target_ref: "nas/app-2",
      via: "messages.send",
      body: "Hi."
    }

    assert %{"sender_ref" => "bw-1"} = Outbox.wire(row)

    # The session is work, its repo is personal. Then the session is personal too.
    bw = Repo.get_by!(Ontic.Workers.Worker, ticket_ref: "bw-1")
    bw = domain!(bw, :personal)
    refute Map.has_key?(Outbox.wire(row), "sender_ref")
    domain!(bw, :work)
    worker |> Ecto.Changeset.change(domain: :personal) |> Repo.update!()
    refute Map.has_key?(Outbox.wire(row), "sender_ref")
  end

  @tag spec: "ontic.workers.team"
  test "a start names the workers on other machines through this one, or directly when they are linked",
       %{pm: pm} do
    snapshot = &%{status: :online, snapshot: %{"workers" => [%{"ref" => &1, "domain" => "work"}]}}
    FleetStub.peer!("annex", snapshot.("app-1"))
    FleetStub.peer!("nas", snapshot.("app-2"))
    # One that finished its turn still reads what is written to it.
    Repo.update_all(from(w in RemoteNotify, where: w.peer == "nas"),
      set: [status: :notified, last_state: "idle"]
    )

    names = Team.names_for(pm, :work)
    assert Enum.sort(names) == ["homebox/annex/app-1", "homebox/nas/app-2"]

    # Read on nas, which knows annex, and then on nas without that link.
    put_env(Ontic.Instances.Config, name: "nas")
    starter = %{"peer" => "homebox", "session_id" => pm.id}
    assert Team.with_names(starter, names)["team"] == ["annex/app-1"]
    link!(%{"homebox" => ["work"]})
    File.rm(Ontic.Fleet.Peer.key_path("annex"))
    assert Team.with_names(starter, names)["team"] == ["homebox/annex/app-1"]

    assert Team.with_names(starter, ["homebox/a b/x", "other/annex/x", "homebox/x/y/z"]) ==
             starter
  end
end
