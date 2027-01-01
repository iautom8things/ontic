defmodule Ontic.Terminals.BackendTest do
  use ExUnit.Case, async: true

  alias Ontic.FakeTerminals, as: Fake
  alias Ontic.Terminals.Backend

  @moduletag :runtime

  defp spec,
    do: %{
      idempotency_key: Ecto.UUID.generate(),
      domain: :work,
      title: nil,
      cwd: "/work/app",
      launch: :shell,
      size: {80, 24}
    }

  defp open! do
    {:ok, ref} = Fake.create(spec())
    {:ok, conn} = Fake.open(ref, self())
    {ref, conn}
  end

  @tag spec: "ontic.terminals.hidden_input"
  test "input is hidden at a password prompt, and when the backend cannot tell" do
    hidden? = &Backend.hidden_input?(%{canonical?: &1, echo?: &2})

    assert hidden?.(true, false)
    assert hidden?.(:unknown, :unknown)
    assert hidden?.(true, :unknown)
    assert hidden?.(:unknown, false)
    # A shell's line editor shows what is typed by itself.
    refute hidden?.(false, false)
    refute hidden?.(true, true)
  end

  @tag spec: "ontic.terminals.contract"
  test "a second create with one key makes no second terminal, and a ref survives JSON" do
    spec = spec()
    {:ok, ref} = Fake.create(spec)
    assert {:ok, ^ref} = Fake.create(spec)
    ref = ref |> Jason.encode!() |> Jason.decode!()
    assert {:ok, %{cwd: "/work/app", alive?: true}} = Fake.facts(ref)
  end

  @tag spec: "ontic.terminals.contract"
  test "one sink follows a terminal, and the next can once it is gone" do
    {ref, _conn} = open!()
    assert {:error, :already_open} = Fake.open(ref, self())

    {:ok, other} = Fake.create(spec())
    {sink, down} = spawn_monitor(fn -> receive(do: (:stop -> :ok)) end)
    {:ok, _conn} = Fake.open(other, sink)
    send(sink, :stop)
    assert_receive {:DOWN, ^down, _, _, _}
    assert {:ok, _conn} = Fake.open(other, self())
  end

  @tag spec: "ontic.terminals.contract"
  test "a seed covers what came before it and nothing after" do
    {ref, conn} = open!()
    Fake.print(ref, "one\r\n")
    assert :ok = Fake.seed(conn, 1_000)
    Fake.print(ref, "two")

    assert {:messages,
            [
              {:terminal_bytes, "one\r\n"},
              {:terminal_seed, {:ok, %{vt: "one\r\n", size: {80, 24}}}},
              {:terminal_bytes, "two"}
            ]} = Process.info(self(), :messages)

    assert :ok = Fake.seed(conn, 3)
    assert_received {:terminal_seed, {:ok, %{vt: "two"}}}
    assert {:ok, "one\ntwo"} = Fake.read_text(ref, lines: 10)
  end

  @tag spec: "ontic.terminals.contract"
  test "a request for a size gives way to a native client, and a take does not" do
    {ref, conn} = open!()
    Fake.put_facts(ref, size_owner: :other)
    assert :ok = Fake.resize(conn, {100, 30}, :request)
    refute_received {:terminal_size, _, _, _}
    assert :ok = Fake.resize(conn, {100, 30}, :take)
    assert_received {:terminal_size, 100, 30, :ontic}
  end

  @tag spec: "ontic.terminals.contract"
  test "an ended terminal says so once, and everything after answers gone" do
    {ref, conn} = open!()
    :ok = Fake.input(conn, {:keys, [:ctrl_c]})
    assert [{:keys, [:ctrl_c]}] = Fake.inputs(ref)
    Fake.exit_program(ref, 3)
    assert_received {:terminal_exit, 3}
    assert {:error, :gone} = Fake.input(conn, {:bytes, "x"})
    assert :ok = Fake.close(ref)
  end
end
