Code.require_file("helpers.exs", __DIR__)

defmodule Ontic.Workers.AdmissionTest do
  # A start that a linked machine sends on its own gets one of four answers
  # before anything is prepared here, on the fake harness and the fake git.
  use Ontic.RuntimeCase, async: true

  @moduletag :workers
  @moduletag spec: "ontic.workers.admission"

  import Ontic.WorkersHelpers

  alias Ontic.{FleetStub, Instances, Repo, Workers}
  alias Ontic.Ops.Capacity
  alias Ontic.Workers.{Admission, Worker}

  @session "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11"

  setup do
    FleetStub.use_stub!()
    link!(%{"spillover_here" => true})
    boards!(%{"triage" => [project: "triage", tickets: ~w(bw-9k1 bw-7q2)]})
    :ok
  end

  defp link!(fields) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.write!(Instances.peers_path(), Jason.encode!([Map.merge(entry, fields)]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp start(ref, opts \\ []) do
    caller = Workers.remote_caller({:remote_agent, "annex", "triage-pm", @session, :work})
    Workers.start(caller, ref, Keyword.merge([place: "auto", profile: "work"], opts))
  end

  defp starting!(ref),
    do: insert_worker!(%{ticket_ref: ref, mode: :prompt, repo: "/tmp/x", status: :starting})

  test "it takes a start at once, and the same one again finds its worker" do
    id = Ecto.UUID.generate()

    assert {:ok, %{admission: "accepted", ticket: "bw-9k1", status: "starting"}} =
             start("bw-9k1", start_id: id)

    assert eventually(fn -> worker!("bw-9k1").status == :started end)
    assert {:ok, %{admission: "existing"}} = start("bw-9k1", start_id: id)
    assert {:ok, %{admission: "existing"}} = start("bw-9k1")

    # A known start still gets its worker when this machine takes no more.
    link!(%{"may_start_here" => false})
    assert {:ok, %{admission: "existing"}} = start("bw-9k1", start_id: id)
  end

  test "work that would wait is busy and leaves nothing, and a start by name queues" do
    for n <- 1..Workers.cap(), do: starting!("adhoc-here-#{n}")

    assert {:ok, %{admission: "busy", message: why}} = start("bw-9k1")
    assert why == "#{Instances.name()} has no free place for a worker."
    assert Workers.get("bw-9k1") == nil

    assert {:ok, %{status: "queued"} = answer} = start("bw-9k1", place: nil)
    refute Map.has_key?(answer, :admission)
  end

  test "two workers that are still being set up make it busy" do
    for n <- 1..2, do: starting!("adhoc-here-#{n}")
    assert {:ok, %{admission: "busy", message: why}} = start("bw-9k1")
    assert why =~ "is still setting up 2 workers."
  end

  test "heavy work does not come to a full machine and light work does" do
    put_env(Admission, capacity: fn -> %{Capacity.unknown() | cpu_free: 0.02} end)
    assert {:ok, %{admission: "busy", message: why}} = start("bw-9k1")
    assert why =~ "is short of free CPU."
    assert Repo.aggregate(Worker, :count) == 0

    assert {:ok, %{admission: "accepted"}} = start("bw-9k1", work: "light")
    assert eventually(fn -> worker!("bw-9k1").status == :started end)
  end

  test "nothing comes by itself while a disk of Ontic is almost full, and a start by name does" do
    put_env(Admission, low_disks: fn -> ["/data"] end)
    link!(%{"spillover_here" => true})

    for opts <- [[], [place: "host"], [place: "spread", work: "light"]] do
      assert {:ok, %{admission: "busy", message: why}} = start("bw-9k1", opts)
      assert why == "A disk of #{Instances.name()} is almost full."
    end

    assert Repo.aggregate(Worker, :count) == 0
    assert {:ok, %{ticket: "bw-9k1"}} = start("bw-9k1", place: nil)
    assert eventually(fn -> worker!("bw-9k1").status == :started end)
  end

  test "it says why it cannot run the work" do
    assert {:ok, %{admission: "ineligible", message: _}} = start("bw-none")
    assert {:error, _} = start("bw-none", place: nil)
    assert Repo.aggregate(Worker, :count) == 0
  end

  test "each switch covers its own way in, and a link from before them keeps what it had" do
    link!(%{})
    assert {:ok, %{admission: "ineligible", message: why}} = start("bw-9k1")
    assert why =~ "takes no work from annex by itself."
    assert {:ok, %{ticket: "bw-9k1"}} = start("bw-9k1", place: nil)

    link!(%{"may_start_here" => false, "spillover_here" => true})
    assert {:ok, %{admission: "ineligible"}} = start("bw-7q2")
    assert {:error, why} = start("bw-7q2", place: nil)
    assert why =~ "does not let annex start work there."
    assert Workers.get("bw-7q2") == nil
  end

  @tag spec: "ontic.workers.host"
  test "work for the Host saved there needs no work by itself, but the switch for starts" do
    link!(%{})
    assert {:ok, %{admission: "accepted"}} = start("bw-9k1", place: "host")
    assert eventually(fn -> worker!("bw-9k1").status == :started end)

    link!(%{"may_start_here" => false, "spillover_here" => true})
    assert {:ok, %{admission: "ineligible", message: why}} = start("bw-7q2", place: "host")
    assert why =~ "does not let annex start work there."
  end

  test "what a machine is short of, and unknown is never short" do
    known = &Map.merge(Capacity.unknown(), &1)
    assert Admission.short(Capacity.unknown()) == nil
    assert Admission.short(known.(%{cpu_free: 0.0})) == "free CPU"
    assert Admission.short(known.(%{memory_level: :critical})) == "memory"
    assert Admission.short(known.(%{memory_stall: 60.0})) == "memory"
    assert Admission.short(known.(%{memory_total: 100, memory_free: 5})) == "memory"
    assert Admission.short(known.(%{memory_free: 5})) == nil
    assert Admission.short(known.(%{disk_free: 0})) == "disk space"

    free = %{cpu_free: 0.9, memory_total: 100, memory_free: 50, memory_stall: 0.0}
    assert Admission.short(known.(Map.put(free, :disk_free, 2 ** 40))) == nil
  end

  test "a third setup waits for its turn, and a stop ends the wait" do
    parent = self()
    never = fn -> false end

    # Each task runs for this test, so all share its turns.
    held =
      for n <- 1..2 do
        Task.async(fn ->
          Admission.in_turn(
            fn ->
              send(parent, {:in, n})
              receive do: (:go -> n)
            end,
            never
          )
        end)
      end

    assert_receive {:in, 1}
    assert_receive {:in, 2}

    assert Admission.in_turn(fn -> :ran end, fn -> true end) == :cancelled

    third = Task.async(fn -> Admission.in_turn(fn -> :third end, never) end)
    refute Task.yield(third, 0)
    send(hd(held).pid, :go)
    assert Task.await(third) == :third

    send(List.last(held).pid, :go)
    assert Task.await_many(held) == [1, 2]
  end
end
