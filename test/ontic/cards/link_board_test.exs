defmodule Ontic.Cards.LinkBoardTest do
  # The answer that links a ticket board to the project of the thread that asks.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :holds
  @moduletag spec: "ontic.attention.answer_acts"

  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{Holds, Projects, Tools}
  alias Ontic.Bw.Store
  alias Ontic.Holds.{Hold, Notify}
  alias Ontic.Projects.BoardLinks

  setup do
    seed = seed!()
    u = System.unique_integer([:positive])

    boards =
      for {name, domain} <- [api: :work, notes: :personal], into: %{} do
        path = "/link-board/#{u}/#{name}-#{u}"
        :ok = Store.put_for_test(%{path: path, domain: domain}, [])
        {name, path}
      end

    {:ok,
     seed: seed, u: u, boards: boards, work: project!(:work, u), home: project!(:personal, u)}
  end

  defp project!(domain, u) do
    slug = "#{domain}-#{u}"

    {:ok, project} =
      Projects.create(:owner, %{name: "Payroll #{slug}", slug: slug, domain: domain})

    project
  end

  defp ctx(c, project, scope) do
    session = session!(c.seed.pm, %{status: :waiting, project_id: project && project.id})
    %{Tools.Context.for_session(session, DateTime.utc_now()) | scope: {:agent, scope}}
  end

  defp ask(ctx, board) do
    Tools.Decisions.call(
      "decisions.ask",
      %{
        "topic" => "The board",
        "question" => "Link it?",
        "options" => [
          %{"label" => "Link it", "does" => "link_board", "board" => board},
          %{"label" => "Leave it"}
        ]
      },
      ctx
    )
  end

  defp card!(ctx, board) do
    assert {:ok, %{hold_id: id}} = ask(ctx, board)
    Holds.get(id)
  end

  defp later, do: DateTime.add(DateTime.utc_now(), 7)
  defp linked(project), do: for(board <- BoardLinks.for_project(project), do: board.path)

  test "the tap links the board, and the agent hears it with a link to the Board tab", c do
    hold = card!(ctx(c, c.work, :work), c.boards.api)
    assert [%{"act" => act}, _leave] = hold.payload["options"]
    assert act["line"] =~ "Ontic links the board api-#{c.u} to the project #{c.work.name}."
    assert act["line"] =~ "Unlink on the project's Board tab takes it back."
    refute act["line"] =~ "work login"
    # A linked machine draws the card too, and learns no path of this one.
    refute inspect(act) =~ c.boards.api

    assert {:ok, _kept} = Holds.answer_decision(hold.id, "Link it")
    assert linked(c.work) == []
    assert {:error, :acting} = Holds.send_answer(hold.id, later())
    assert linked(c.work) == [c.boards.api]

    assert {:ok, %{hold: sent}} = Holds.send_answer(hold.id, later())
    assert %{"did" => did, "path" => path} = sent.payload["decision"]
    assert did == "api-#{c.u} is linked to #{c.work.name}."
    assert path == "/projects/#{c.work.slug}?tab=tickets"
    assert [%{args: %{"text" => text}}] = all_enqueued(worker: Notify)
    assert text =~ "Ontic did it: #{did}"
  end

  test "a board that is linked or gone meanwhile changes nothing, and the card says why", c do
    hold = card!(ctx(c, c.work, :work), c.boards.api)
    {:ok, _} = BoardLinks.link(c.work, c.boards.api, by: :owner)
    assert {:error, {:refused, why}} = Holds.answer_decision(hold.id, "Link it")
    assert why == "#{c.work.name} already has the board api-#{c.u}."

    # Unlinked again, the same tap goes through. A restart before it began leaves the card open.
    {:ok, _} = BoardLinks.unlink(c.work, c.boards.api, by: :owner)
    assert {:ok, _} = Holds.answer_decision(hold.id, "Link it")
    assert {:error, :acting} = Holds.send_answer(hold.id, later())
    {:ok, _} = BoardLinks.unlink(c.work, c.boards.api, by: :owner)
    assert {:error, {:refused, "Could not link" <> _}} = Holds.send_answer(hold.id, later())
    assert Hold.asking?(Holds.get(hold.id))
    refute_enqueued(worker: Notify)
  end

  test "a work project gets no personal board, and a work agent hears of none", c do
    rule = "Opened no card. A work project cannot link a personal board."
    assert {:error, ^rule} = ask(ctx(c, c.work, :personal), c.boards.notes)

    for project <- [c.work, c.home] do
      assert {:error, why} = ask(ctx(c, project, :work), c.boards.notes)
      assert why =~ "no such board"
      refute why =~ "notes-#{c.u}."
      refute why =~ "notes-#{c.u},"
    end

    # A project that turned into a work one after the card is refused at the tap.
    hold = card!(ctx(c, c.home, :personal), c.boards.notes)
    assert hd(hold.payload["options"])["act"]["line"] =~ "also those on a work login"
    {:ok, _} = Projects.update(:owner, c.home, %{domain: :work})

    assert {:error, {:refused, "A work project cannot link a personal board."}} =
             Holds.answer_decision(hold.id, "Link it")

    assert linked(c.home) == []
  end

  test "it needs a board and a project", c do
    assert {:error, "Opened no card. Name the board" <> _} = ask(ctx(c, c.work, :work), nil)

    assert {:error, "Opened no card. This thread is in no project" <> _} =
             ask(ctx(c, nil, :work), c.boards.api)
  end
end
