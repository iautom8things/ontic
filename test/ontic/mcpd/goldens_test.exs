defmodule Ontic.Mcpd.GoldensTest do
  # Ontic's copy of mcpd's loopback API goldens (stage M's
  # test/fixtures/ontic_api), pinned by sha256 in SHA256SUMS, and replayed
  # through Ontic.Mcpd.Client over Req.Test, so CI opens no socket.
  use ExUnit.Case, async: true

  @moduletag :mcpd

  alias Ontic.Holds.Sender
  alias Ontic.Mcpd.Client
  alias Ontic.ScratchMcpd

  # The files whose sha256 differs from its pin, by name.
  defp drifted(dir) do
    for line <- dir |> Path.join("SHA256SUMS") |> File.read!() |> String.split("\n", trim: true),
        [pin, name] = String.split(line, ~r/\s+/, parts: 2),
        hash =
          :crypto.hash(:sha256, File.read!(Path.join(dir, name))) |> Base.encode16(case: :lower),
        hash != pin,
        do: name
  end

  @tag spec: "ontic.outbox.goldens_pinned"
  test "every golden matches its pin, and every golden file is pinned" do
    dir = ScratchMcpd.fixtures()
    assert drifted(dir) == []

    pinned =
      for line <- dir |> Path.join("SHA256SUMS") |> File.read!() |> String.split("\n", trim: true),
          do: line |> String.split(~r/\s+/, parts: 2) |> List.last()

    assert Enum.sort(pinned) ==
             dir |> File.ls!() |> Enum.reject(&(&1 == "SHA256SUMS")) |> Enum.sort()
  end

  @tag spec: "ontic.outbox.goldens_pinned"
  @tag spec: "ontic.outbox.scn.golden_drift_fails"
  test "one byte changed in cards_list.json fails the pin and names the file" do
    copy = Ontic.TestTmp.dir!("goldens")
    File.cp_r!(ScratchMcpd.fixtures(), copy)
    path = Path.join(copy, "cards_list.json")
    <<first, rest::binary>> = File.read!(path)
    File.write!(path, <<first + 1, rest::binary>>)

    assert drifted(copy) == ["cards_list.json"]
  end

  @tag spec: "ontic.outbox.goldens_pinned"
  @tag spec: "ontic.outbox.scn.goldens_replayed"
  test "listing cards replays the golden with mcpd's own digests and opens no socket" do
    opts = ScratchMcpd.stub!()
    golden = ScratchMcpd.golden!("cards_list")

    assert {:ok, %{"cards" => cards, "draining" => false}} = Client.list_cards(opts)
    assert cards == golden["response"]["body"]["cards"]

    assert Enum.map(cards, & &1["digest"]) == [
             "sha256:95111c1a3fa298f398fe7e33eca1c111e089f796ac828738b5f128c2bf9d1b5a",
             "sha256:449022a836f03ecd8dc042130ff637ba168dfc94cce42842dfa89c0cd3aa5c83",
             "sha256:92937ddb491900a757ef74d4296598e0643281326cad87d54b10b7a0b30ee2db"
           ]

    assert_received {:mcpd, :ontic, %{method: "GET", path: "/ontic/cards", headers: headers}}
    assert headers["authorization"] == "Bearer " <> golden!("bearer")["bearer"]
  end

  @tag spec: "ontic.outbox.goldens_pinned"
  test "a withdrawn card reads as no decision of the owner, from the call and from the outcome" do
    opts =
      ScratchMcpd.stub!(%{outcome: fn "h-3" -> golden!("hold_withdrawn")["response"]["body"] end})

    assert {:ok, %{"decisions" => decisions}} = Client.list_cards(opts)
    assert "withdraw" in decisions

    withdraw = golden!("decide_withdraw_by_hold")
    assert {:ok, answer} = Client.decide(withdraw["request"]["body"], opts)
    assert answer == withdraw["response"]["body"]

    assert {:ok, %{"decision" => "withdrawn", "outcome" => "not_run"}} =
             Client.outcome("h-3", opts)

    # mcpd's words to the call that waited on the card. A rejection would deny the draft.
    words = "Withdrawn in Ontic before approval. Nothing was run."
    assert Sender.classify({:ok, ScratchMcpd.result(words, true)}) == :dropped
  end

  defp golden!(name), do: ScratchMcpd.golden!(name)
end
