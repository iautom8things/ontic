Code.require_file("attention_helper.exs", __DIR__)

defmodule Ontic.Attention.CardWithTicketTest do
  # A decision about a bw ticket is one item with it: the card stands for both, and the
  # answer goes on the ticket.
  # async: false -- the fake bw, home's store and the board store are global
  use Ontic.DataCase, async: false
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds
  @moduletag spec: "ontic.attention.card_with_ticket"

  import Ontic.AttentionFakes

  import Ontic.ToolsHelpers,
    only: [env_project!: 0, seed!: 0, session!: 2, ctx: 1, use_secrets: 1]

  alias Ontic.{Attention, Holds, Tools}
  alias Ontic.AttentionFakes.Bw, as: FakeBw
  alias Ontic.Jobs.TicketAnswer
  alias Ontic.Projects.BoardLinks

  setup do
    fresh_store!()
    board = Path.join(Ontic.TestTmp.dir!("boards"), "garden")
    File.mkdir_p!(board)

    fake_bw!(%{board => [ticket("gd-1", "Watering plan", ["bug", "needs-owner"])]},
      listed: [{board, :work}]
    )

    history!(board, "gd-1", "label gd-1 +needs-owner", "2026-12-04T08:00:00Z")
    Attention.refresh()
    session = session!(seed!().pm, %{status: :waiting})
    {:ok, board: board, ctx: ctx(session)}
  end

  defp ask!(c, extra \\ %{}) do
    args = Map.merge(ask_args("gd-1", c.board), extra)
    {:ok, %{hold: ref}} = Tools.call(c.ctx, "decisions.ask", args)
    Holds.get(ref)
  end

  defp ask_args(ticket, board) do
    %{
      "topic" => "Watering",
      "question" => "Morning or evening?",
      "options" => ["Morning", "Evening"],
      "ticket" => ticket,
      "board" => board
    }
  end

  defp answer!(hold, choice, note \\ nil) do
    {:ok, %{id: id}} = Holds.answer_decision(hold, choice, note)
    {:ok, _sent} = Holds.send_answer(id, DateTime.add(DateTime.utc_now(), 7))
    :ok
  end

  defp tell(hold) do
    [args] =
      for %{args: %{"hold_id" => id} = a} <- all_enqueued(worker: TicketAnswer),
          id == hold.id,
          do: a

    perform_job(TicketAnswer, args)
  end

  defp on_board(board) do
    [ticket] = Agent.get(FakeBw, & &1.boards)[board]
    {ticket["labels"], for(c <- ticket["comments"] || [], do: c["text"])}
  end

  defp flagged, do: for(r <- Attention.refresh().flagged, do: r.data.ticket.id)

  defp remote!(board, url),
    do: File.write!(Path.join(board, ".git/config"), "[remote \"origin\"]\n\turl = #{url}\n")

  @tag spec: "ontic.domains.req.scoped_reads"
  test "a session on a work login asks about its own personal project's tickets, and no other's",
       c do
    project = env_project!()

    {:ok, %{agent: agent}} =
      Ontic.Agents.create(:owner, %{
        slug: "orchard-pm",
        name: "Orchard PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask,
        tools: ["decisions.ask", "bw.list"]
      })

    folder = Path.dirname(c.board)
    [own, other] = for name <- ["orchard", "cellar"], do: Path.join(folder, name)
    Enum.each([own, other], &File.mkdir_p!/1)
    stop_supervised!(FakeBw)

    fake_bw!(%{own => [ticket("or-1", "Pruning", [])], other => [ticket("ce-1", "Wine", [])]},
      listed: [{own, :personal}, {other, :personal}]
    )

    # Another personal project works in the folder that holds both boards.
    {:ok, _} =
      Ontic.Projects.create(:owner, %{name: "Estate", domain: :personal, workdir: folder})

    c = %{c | ctx: ctx(session!(agent, profile: "work", domain: :work, status: :waiting))}
    asks = &Tools.call(c.ctx, "decisions.ask", ask_args(&1, &2))
    closed = "Work profiles never read personal boards."

    refused = fn answer ->
      assert {:error, reason} = answer
      assert reason =~ closed
    end

    refused.(asks.("or-1", own))

    {:ok, _} = BoardLinks.link(project, own)
    assert {:ok, %{hold: ref}} = asks.("or-1", own)
    :ok = ref |> Holds.get() |> answer!("Morning")
    assert :ok = ref |> Holds.get() |> tell()
    assert {_labels, [comment]} = on_board(own)
    assert comment =~ "Morning"

    refused.(asks.("ce-1", other))
    assert {:ok, %{boards: [^own]}} = Tools.call(c.ctx, "bw.list", %{})

    {:ok, _} = BoardLinks.unlink(project, own)
    refused.(asks.("or-1", own))
  end

  @tag spec: "ontic.attention.scn.card_with_ticket"
  test "the card takes the ticket's place, and its answer goes on the ticket and takes the label off",
       c do
    assert flagged() == ["gd-1"]
    hold = ask!(c)
    assert flagged() == []
    assert %{"kind" => "link", "url" => "https://bw.test/gd-1"} = List.last(hold.payload["about"])

    answer!(hold, "Morning", "Not on Sundays")
    # Before the job ran, and after a try that failed, the ticket does not come back.
    assert flagged() == []
    Agent.update(FakeBw, &Map.put(&1, :refuse_label, "The board is locked."))
    assert {:error, "The board is locked."} = tell(hold)
    assert flagged() == []
    assert Holds.get(hold.id).status == :approved

    Agent.update(FakeBw, &Map.delete(&1, :refuse_label))
    assert :ok = tell(hold)
    assert on_board(c.board) == {["bug"], ["Answered (#{hold.ref}): Morning\n\nNot on Sundays"]}

    # Flagged anew, it is a new request.
    {:ok, _} = Ontic.Bw.label(:owner, c.board, "gd-1", ["needs-owner"], [])
    assert flagged() == ["gd-1"]
    assert :ok = tell(hold)
    assert {["bug", "needs-owner"], [_one]} = on_board(c.board)
  end

  test "a dismissal says so with the owner's words, and a card its agent took back leaves the ticket",
       c do
    taken_back = ask!(c)
    {:ok, _} = Tools.call(c.ctx, "decisions.withdraw", %{"hold" => taken_back.ref})
    assert flagged() == ["gd-1"]
    assert all_enqueued(worker: TicketAnswer) == []

    hold = ask!(c)
    {:ok, _} = Holds.deny(:owner, hold.ref, "Ask the gardener.")
    assert flagged() == []
    assert :ok = tell(hold)
    assert on_board(c.board) == {["bug"], ["Dismissed (#{hold.ref}): Ask the gardener."]}
  end

  test "the label stays while another card asks about the ticket", c do
    first = ask!(c)
    second = ask!(c, %{"topic" => "Hose"})
    answer!(first, "Morning")
    assert :ok = tell(first)
    assert {["bug", "needs-owner"], [_answer]} = on_board(c.board)
    assert flagged() == []

    answer!(second, "Evening")
    assert :ok = tell(second)
    assert {["bug"], [_first, _second]} = on_board(c.board)
  end

  # GitHub's word on every repo: private, public or no answer.
  defp github!(private) do
    Req.Test.stub(Ontic.Req, fn conn ->
      if private == nil,
        do: Plug.Conn.send_resp(conn, 502, ""),
        else: Req.Test.json(conn, %{"data" => %{"repository" => %{"isPrivate" => private}}})
    end)
  end

  # What the ticket says after an answer, with `#` for the card's number.
  defp said(c, choice, note \\ nil) do
    hold = ask!(c)
    answer!(hold, choice, note)
    said_of(c, hold)
  end

  defp said_of(c, hold) do
    assert :ok = tell(hold)
    {_labels, texts} = on_board(c.board)
    String.replace(List.last(texts), hold.ref, "#")
  end

  test "a private board of the owner's own account gets the option and their words", c do
    github!(true)
    remote!(c.board, "git@github.com:Work-Account/garden.git")
    assert said(c, "Morning", "Not on Sundays") == "Answered (#): Morning\n\nNot on Sundays"
    assert said(c, "", "At noon.") == "Answered (#): At noon."
  end

  test "a private board of a company gets the option and none of the owner's words", c do
    github!(true)
    remote!(c.board, "git@github.com:acme/garden.git")
    assert said(c, "Morning", "Not on Sundays") == "Answered (#): Morning"
    assert said(c, "", "At noon.") == "Answered the question # in Ontic."

    hold = ask!(c)
    {:ok, _} = Holds.deny(:owner, hold.ref, "Ask the gardener.")
    assert said_of(c, hold) == "Dismissed the question # in Ontic."

    # One remote of somebody else is enough.
    File.write!(
      Path.join(c.board, ".git/config"),
      "[remote \"origin\"]\n\turl = git@github.com:work-account/garden.git\n" <>
        "[remote \"up\"]\n\turl = git@github.com:acme/garden.git\n"
    )

    assert said(c, "Evening", "Not on Sundays") == "Answered (#): Evening"
  end

  test "a public board, or one that Ontic cannot tell about, hears only that there is an answer",
       c do
    remote!(c.board, "git@github.com:work-account/garden.git")
    github!(false)
    assert said(c, "Morning") == "Answered the question # in Ontic."
    github!(nil)
    assert said(c, "Morning") == "Answered the question # in Ontic."
    github!(true)
    remote!(c.board, "https://git.example.com/work-account/garden.git")
    assert said(c, "Morning") == "Answered the question # in Ontic."
  end

  test "words with a secret stay off the ticket", c do
    hold = ask!(c)
    {:ok, _} = Holds.deny(:owner, hold.ref, "Use the key in the shed.")
    use_secrets(impl: Ontic.FoundSecrets)
    [%{args: args}] = all_enqueued(worker: TicketAnswer)
    assert :ok = perform_job(TicketAnswer, %{args | "note" => "ghp_ is the key"})
    assert {["bug"], [text]} = on_board(c.board)
    assert text == "Dismissed the question #{hold.ref} in Ontic."
  end

  test "a ticket that cannot be read opens no card", c do
    args = %{
      "topic" => "T",
      "question" => "Q?",
      "options" => ["A"],
      "ticket" => "gd-9",
      "board" => c.board
    }

    assert {:error, text} = Tools.call(c.ctx, "decisions.ask", args)
    assert text =~ "Opened no card, because the ticket gd-9 could not be read. no ticket gd-9"
  end

  test "a linked machine's card takes the place of the ticket here", c do
    hold = ask!(c)
    [row] = for r <- Attention.state().rows, r.kind == :decision_ask, do: r
    detail = OnticWeb.Peer.OperatorController.detail(row)
    assert detail["hold"]["payload"]["ticket"]["board"] == "garden"
    {:ok, _} = Tools.call(c.ctx, "decisions.withdraw", %{"hold" => hold.ref})
    assert flagged() == ["gd-1"]

    item = %{
      "id" => "decision-h-1",
      "group" => "decide",
      "kind" => "decision_ask",
      "title" => "Watering",
      "detail" => detail,
      "digest" => Ontic.Fleet.Remote.digest(detail)
    }

    linked =
      Ontic.Fleet.Remote.rows([
        %{
          enabled: true,
          name: "annex",
          status: :online,
          allowed_domains: [:work],
          snapshot: Map.put(Ontic.FleetStub.snapshot(), "waiting", [item])
        }
      ])

    assert [%{kind: :decision_ask}] = linked
    assert Attention.Shared.without_cards(Attention.state().flagged, [], linked) == []
  end
end
