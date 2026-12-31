defmodule Ontic.Sentry.ClaimTest do
  # Which machine watches a Sentry project, over boards that share a remote (ontic.sentry.claim).
  use Ontic.DataCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.sentry.claim"

  alias Ontic.{Bw, SharedBoards}
  alias Ontic.Sentry.Claim

  @place %{tenant: "sentry.example/acme", project_id: "41", slug: "checkout-api"}
  @harbor "/boards/harbor"
  @ridge "/boards/ridge"

  setup do
    {:ok, boards: SharedBoards.start!([@harbor, @ridge])}
  end

  defp harbor(place \\ @place, mine \\ nil), do: Claim.take(@harbor, place, mine, "harbor")
  defp ridge(place \\ @place), do: Claim.take(@ridge, place, nil, "ridge")

  defp said(boards) do
    for %{"comments" => comments} <- SharedBoards.tickets(boards), c <- comments, do: c["text"]
  end

  test "the first machine takes it, and the second hears who has it", %{boards: boards} do
    assert {:ok, %{ticket_id: id, home_gen: 1} = claim} = harbor()
    assert {:error, {:held, "harbor", 1}} = ridge()

    assert [%{"id" => ^id, "status" => "open", "description" => text}] =
             SharedBoards.tickets(boards)

    assert text =~ "\nontic-sentry-watch: sentry.example/acme/41\n"
    assert said(boards) == ["ontic-sentry-home: gen=1 machine=harbor"]
    assert :ok = Claim.ours(@harbor, claim, "harbor")
  end

  test "two machines at the same moment: at most one has it, in any order of their commands", c do
    for seed <- 1..60 do
      boards = SharedBoards.clear(c.boards)
      answers = SharedBoards.race(boards, [{@harbor, &harbor/0}, {@ridge, &ridge/0}], seed)
      won = for {:ok, claim} <- answers, do: claim

      assert length(won) <= 1, "seed #{seed}: #{inspect(answers)}"
      for {:error, why} <- answers, do: assert(why == :met_another or match?({:held, _, _}, why))

      # Whoever lost holds nothing, so a later try is not blocked by it.
      if won == [], do: assert({:ok, _} = harbor())
    end
  end

  test "another Sentry project has a claim of its own, also when its number begins the same" do
    assert {:ok, %{ticket_id: one}} = harbor(%{@place | project_id: "411"})
    assert {:ok, %{ticket_id: two, home_gen: 1}} = ridge()
    assert one != two
  end

  test "without a remote, or when it does not answer, nobody takes anything", %{boards: boards} do
    SharedBoards.down(boards, @harbor, :none)
    assert {:error, :no_remote} = harbor()
    SharedBoards.down(boards, @ridge)
    assert {:error, {:board, _}} = ridge()
    assert SharedBoards.tickets(boards) == []
  end

  test "a claim that somebody closed stops the watch and frees nothing" do
    {:ok, claim} = harbor()
    {:ok, _} = Bw.sync({:system, :test}, @ridge)
    {:ok, _} = Bw.close({:system, :test}, @ridge, claim.ticket_id)
    {:ok, _} = Bw.sync({:system, :test}, @ridge)
    assert {:error, :closed} = Claim.ours(@harbor, claim, "harbor")
    assert {:error, {:held, "harbor", 1}} = ridge()

    # Its own machine takes the watch it had up again.
    mine = %{home_gen: 1, history: {0, "-"}}
    assert {:ok, %{home_gen: 2} = again} = harbor(@place, mine)
    assert :ok = Claim.ours(@harbor, again, "harbor")

    # One stop ends both numbers.
    :ok = Claim.stop(@harbor, again, {0, "-"}, "harbor")
    assert {:error, {:moved, "harbor"}} = ridge()
    assert {:ok, %{home_gen: 3}} = harbor(@place, %{mine | home_gen: 2})
  end

  test "a watch that ended goes on on the same machine, and moves to no other by itself" do
    {:ok, claim} = harbor()
    assert :ok = Claim.stop(@harbor, claim, {57, "abc"}, "harbor")
    assert {:error, :closed} = Claim.ours(@harbor, claim, "harbor")
    assert {:error, {:moved, "harbor"}} = ridge()

    # A database without its rows, or an old copy of them, is no way to go on.
    assert {:error, {:moved, "harbor"}} = harbor()
    old = %{home_gen: 1, history: {56, "abd"}}
    assert {:error, {:moved, "harbor"}} = harbor(@place, old)

    id = claim.ticket_id
    mine = %{home_gen: 1, history: {57, "abc"}}
    assert {:ok, %{ticket_id: ^id, home_gen: 2} = again} = harbor(@place, mine)
    assert :ok = Claim.ours(@harbor, again, "harbor")
    assert {:error, :newer} = Claim.ours(@harbor, claim, "harbor")

    # A late stop under the old number leaves the new owner alone.
    assert :ok = Claim.stop(@harbor, claim, {57, "abc"}, "harbor")
    assert :ok = Claim.ours(@harbor, again, "harbor")
  end

  test "a setup that was cut off after its claim is taken over here, and by no other machine",
       c do
    {:ok, %{ticket_id: id}} = harbor()
    assert {:error, {:held, "harbor", 1}} = ridge()
    assert {:ok, %{ticket_id: ^id, home_gen: 2} = claim} = harbor()
    assert "ontic-sentry-withdrawn: gen=1 machine=harbor" in said(c.boards)

    # Also after a watch that ended, and never past the history it left.
    :ok = Claim.stop(@harbor, claim, {57, "abc"}, "harbor")
    mine = %{home_gen: 2, history: {57, "abc"}}
    {:ok, %{home_gen: 3}} = harbor(@place, mine)
    assert {:ok, %{home_gen: 4} = claim} = harbor(@place, mine)
    :ok = Claim.withdraw(@harbor, claim, "harbor")
    assert {:error, {:moved, "harbor"}} = harbor()
    assert {:error, {:moved, "harbor"}} = ridge()
  end

  test "only whole lines of Ontic's own form count" do
    {:ok, claim} = harbor()

    for text <- [
          "see ontic-sentry-stopped: gen=1 machine=harbor",
          "ontic-sentry-home: gen=2 machine=ridge now",
          "ontic-sentry-home: gen=x machine=ridge"
        ],
        do: {:ok, _} = Bw.comment({:system, :test}, @harbor, claim.ticket_id, text)

    assert {:error, :newer} = Claim.ours(@harbor, claim, "harbor")
  end
end
