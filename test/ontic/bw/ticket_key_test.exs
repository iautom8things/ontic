defmodule Ontic.Bw.TicketKeyTest do
  use Ontic.DataCase, async: true

  @moduletag :bw

  alias Ontic.Bw.{BridgeMapping, Identity, TicketKey}
  alias Ontic.Ontology.Source

  @tag spec: "ontic.worktrees.board_identity"
  test "ordinary commits keep the UUID but unrelated history in the same Git directory does not" do
    board = Ontic.TestTmp.board!(Path.join(Ontic.TestTmp.physical_dir!("history"), "repo"))
    key = Identity.peer_key(board)
    identity = Identity.ensure!(board)
    locator = Identity.locator(identity, board, "hist-1")

    args = [
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.test",
      "commit-tree",
      "HEAD^{tree}"
    ]

    assert {:ok, next} = Ontic.Bw.Provision.git(board, args ++ ["-p", "beadwork", "-m", "Update"])
    assert {:ok, _} = Ontic.Bw.Provision.git(board, ["update-ref", "refs/heads/beadwork", next])
    assert Identity.peer_key(board) == key
    assert Identity.matches?(locator, board)
    assert Identity.ensure!(board) == identity
    assert {:ok, root} = Ontic.Bw.Provision.git(board, args ++ ["-m", "Unrelated root"])
    assert {:ok, _} = Ontic.Bw.Provision.git(board, ["update-ref", "refs/heads/beadwork", root])
    refute Identity.peer_key(board) == key
    refute Identity.matches?(locator, board)
    refute Identity.ensure!(board).id == identity.id
  end

  @tag spec: "ontic.worktrees.board_identity"
  test "the same ticket on separate boards has independent citations and tracker mappings" do
    root = Ontic.TestTmp.dir!("boards")
    left = Ontic.TestTmp.board!(Path.join(root, "left"))
    right = Ontic.TestTmp.board!(Path.join(root, "right"))
    a = TicketKey.claim!(left, "bw-11", false)
    b = TicketKey.claim!(right, "bw-11", true)
    assert a == TicketKey.claim!(left, "bw-11", true)
    assert b == TicketKey.claim!(right, "bw-11", false)
    assert a.worker_ref != b.worker_ref
    assert a.board_uuid != b.board_uuid

    assert {:ok, _} = BridgeMapping.link(a, "github", "org/a#1")
    assert {:ok, _} = BridgeMapping.link(b, "github", "org/b#1")
    assert BridgeMapping.lookup(a, "github").external_id == "org/a#1"
    assert BridgeMapping.lookup(b, "github").external_id == "org/b#1"
    assert {:error, _} = BridgeMapping.link(a, "github", "org/b#1")

    locator = Identity.locator(Identity.ensure!(left), left, a.ticket_id)
    other = Identity.locator(Identity.ensure!(right), right, b.ticket_id)
    assert Identity.matches?(locator, left)
    refute Identity.matches?(locator, right)
    refute Identity.matches?(Map.put(locator, "instance_id", Ecto.UUID.generate()), left)
    assert Source.locator_key(locator) != Source.locator_key(other)
    assert Source.locator_key(locator) == Source.locator_key(Map.delete(locator, "board"))
  end
end
