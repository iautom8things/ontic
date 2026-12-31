Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Sentry.TicketTest do
  # The one ticket of an incident (ontic.sentry.ticket), over boards that share a remote.
  use Ontic.DataCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :tools
  @moduletag spec: "ontic.sentry.ticket"

  import Ontic.SentryRows
  import Ontic.WorkersHelpers, only: [insert_worker!: 1]

  alias Ontic.{Bw, Sentry, SharedBoards}
  alias Ontic.Jobs.SentryTicket
  alias Ontic.Sentry.{Claim, Effects, Facts, Incident, Link, Ticket}

  @board "/tmp/checkout-board"
  @other "/tmp/other-machine"
  @actor {:system, :sentry}

  setup do
    boards = SharedBoards.start!([@board, @other])
    link = link!(%{status: :active})
    place = %{tenant: link.tenant, project_id: "41", slug: "checkout-api"}
    {:ok, %{ticket_id: claim, home_gen: 1}} = Claim.take(@board, place, nil, "harbor")
    link = Repo.update!(Ecto.Changeset.change(link, claim_ticket_id: claim))
    {:ok, boards: boards, link: link, claim: claim}
  end

  defp again(%schema{id: id}), do: Repo.get!(schema, id)

  defp wish(link, row, state) do
    row = Repo.update!(Ecto.Changeset.change(again(row), state: state))
    Sentry.write(link.id, 1, &Effects.put!(&1, row.id, [:ticket], at(0)))
    again(row)
  end

  defp write(row), do: Ticket.write(again(row).ticket_key, DateTime.utc_now())

  defp ours(boards),
    do: for(t <- SharedBoards.tickets(boards), t["description"] =~ "ontic-sentry-issue:", do: t)

  defp written(c, more \\ %{}) do
    row = wish(c.link, incident!(c.link, 1, more), :asked)
    assert :ok = write(row)
    again(row)
  end

  test "it is written once, with the short id and no word of a stranger", c do
    row = written(c, %{exception_type: "Checkout.EmptyCart", file: "lib/cart.ex"})
    assert [%{"id" => id, "title" => "Sentry issue CHECKOUT-31"} = ticket] = ours(c.boards)
    assert {row.ticket_id, row.ticket_error, row.ticket_done_gen} == {id, nil, 1}
    assert ticket["description"] =~ "\nontic-sentry-issue: sentry.example/acme/551\n"
    assert ticket["description"] =~ "Checkout.EmptyCart in lib/cart.ex\n3 events, 1 user since"
    assert :ok = write(row)
    assert length(ours(c.boards)) == 1
  end

  test "a create whose answer was lost, or that was cut off, is found again", c do
    row = wish(c.link, incident!(c.link, 1), :asked)
    SharedBoards.next(c.boards, "create", :lose)
    assert :again = write(row)
    assert %{ticket_id: nil, ticket_error: "Ticket not written yet" <> _} = again(row)
    assert :ok = write(row)
    assert [%{"id" => id}] = ours(c.boards)
    assert %{ticket_id: ^id, ticket_error: nil} = again(row)
  end

  test "a board that does not answer gets none, however long it takes", c do
    row = wish(c.link, incident!(c.link, 1), :asked)
    SharedBoards.down(c.boards, @board)
    for _try <- 1..5, do: assert(:again = write(row))

    assert Bw.list(@actor, @board, %{grep: "ontic-sentry-issue", all: true, links: false}) ==
             {:ok, []}

    SharedBoards.up(c.boards)
    assert :ok = write(row)
    assert [_one] = ours(c.boards)
  end

  test "a ticket from before the first try is named and not taken", c do
    text = Facts.marker(c.link, "551")
    {:ok, %{"id" => old}} = Bw.create(@actor, @board, %{title: "Old", description: text})
    row = wish(c.link, incident!(c.link, 1), :asked)
    tried = DateTime.add(DateTime.utc_now(), 60)
    Repo.update!(Ecto.Changeset.change(row, ticket_tried_at: tried))
    assert :ok = write(row)
    assert %{ticket_id: nil, ticket_error: error} = again(row)
    assert error == "#{old} names this issue already."

    Bw.create(@actor, @board, %{title: "Another", description: text})
    row = wish(c.link, incident!(c.link, 2, %{sentry_issue_id: "5"}), :asked)
    assert :ok = write(row)
    assert %{ticket_id: "" <> _, ticket_error: nil} = again(row)
  end

  test "a number that only begins the same is another issue", c do
    Bw.create(@actor, @board, %{title: "T", description: Facts.marker(c.link, "5512")})
    row = written(c)
    assert row.ticket_id
    assert length(ours(c.boards)) == 2
  end

  test "a late close after the issue came back closes nothing", c do
    row = written(c)
    wish(c.link, row, :closed)
    wish(c.link, row, :new)
    assert :ok = write(row)
    assert [%{"status" => "open"} = ticket] = ours(c.boards)
    assert ticket["history"] == nil
  end

  test "a wish that changes while the close runs is done next", c do
    row = written(c)
    wish(c.link, row, :closed)
    SharedBoards.next(c.boards, "close", fn -> wish(c.link, row, :new) end)
    assert :ok = write(row)
    assert [%{"status" => "open"} = ticket] = ours(c.boards)
    assert ["reopen" <> _, "close" <> _] = Enum.map(ticket["history"], & &1["intent"])
    assert %{ticket_done_gen: 3, ticket_gen: 3} = again(row)
  end

  test "two incidents on one ticket: it closes with the last and opens with the first", c do
    owner = written(c)
    other = incident!(c.link, 2, %{state: :asked, same_as_id: owner.id})
    wish(c.link, owner, :closed)
    assert :ok = write(owner)
    assert [%{"status" => "open"}] = ours(c.boards)

    wish(c.link, other, :closed)
    assert [_one_job] = all_enqueued(worker: SentryTicket)
    assert :ok = write(owner)
    assert [%{"status" => "closed"}] = ours(c.boards)

    wish(c.link, other, :new)
    assert :ok = write(owner)
    assert [%{"status" => "open"}] = ours(c.boards)
  end

  test "it stays open while there is work below it, or when a person opened it again", c do
    row = written(c, %{watch_until: at(0)})
    child = %{title: "Child", description: "", parent: row.ticket_id}
    {:ok, %{"id" => below}} = Bw.create(@actor, @board, child)
    wish(c.link, row, :closed)
    assert :ok = write(row)
    assert again(row).ticket_error == "Left open. Tickets below it are open: #{below}."

    assert [%{"status" => "open", "comments" => [%{"text" => "Left open." <> _}]}] =
             ours(c.boards)

    Bw.close(@actor, @board, below)
    Bw.close(@actor, @board, row.ticket_id)
    Bw.reopen(@actor, @board, row.ticket_id)
    wish(c.link, row, :new)
    wish(c.link, row, :closed)
    assert :ok = write(row)
    assert again(row).ticket_error =~ "Somebody opened it again"
    assert [%{"status" => "open"}] = ours(c.boards)
  end

  test "it stays open while a worker is on it", c do
    row = written(c)

    insert_worker!(%{
      ticket_ref: row.ticket_id,
      project_id: c.link.project_id,
      repo: "/tmp/checkout",
      status: :queued
    })

    wish(c.link, row, :closed)
    assert :ok = write(row)
    assert again(row).ticket_error == "Left open. The worker #{row.ticket_id} is on it."
    assert [%{"status" => "open"}] = ours(c.boards)
  end

  test "a claim that was closed by hand pauses the watch and writes nothing", c do
    row = wish(c.link, incident!(c.link, 1), :asked)
    Bw.close(@actor, @board, c.claim)
    assert :ok = write(row)
    assert ours(c.boards) == []
    assert again(c.link).status == :paused
  end

  test "in shadow there is no job, and a job that is there writes nothing", c do
    row = wish(c.link, incident!(c.link, 1), :asked)
    Repo.update!(Ecto.Changeset.change(c.link, status: :shadow))
    assert :ok = write(row)
    assert ours(c.boards) == []
    Repo.delete_all(Oban.Job)

    quiet = wish(c.link, incident!(c.link, 2), :asked)
    assert {quiet.ticket_want, quiet.ticket_key} == {:open, nil}
    # A ticket from an earlier watch keeps its wish, and hears of it when the shadow ends.
    old = incident!(c.link, 3, %{ticket_id: "chk-9", ticket_want: :open, ticket_board: @board})
    assert wish(c.link, old, :closed).ticket_want == :open
    assert all_enqueued(worker: SentryTicket) == []
  end

  describe "the job" do
    test "is one for a ticket, waits longer each time, and is made again when it is lost", c do
      row = wish(c.link, incident!(c.link, 1), :asked)
      assert [%{args: args}] = all_enqueued(worker: SentryTicket)
      assert args == %{"ticket_key" => row.ticket_key}
      wish(c.link, row, :closed)
      wish(c.link, row, :asked)
      SentryTicket.reconcile()
      assert [_one] = all_enqueued(worker: SentryTicket)

      SharedBoards.down(c.boards, @board)
      assert {:snooze, 60} = perform_job(SentryTicket, args)
      assert {:snooze, 240} = perform_job(SentryTicket, args, meta: %{"snoozed" => 2})
      assert {:snooze, 3600} = perform_job(SentryTicket, args, meta: %{"snoozed" => 12})

      # What Oban itself counts when a job is put off.
      assert %{snoozed: 1} = Oban.drain_queue(queue: :orchestration, with_scheduled: true)
      assert [%{meta: %{"snoozed" => 1}, state: "scheduled"}] = all_enqueued(worker: SentryTicket)
      SharedBoards.up(c.boards)

      Repo.delete_all(Oban.Job)
      SentryTicket.reconcile()
      assert [_again] = all_enqueued(worker: SentryTicket)
      assert :ok = perform_job(SentryTicket, args)

      Repo.delete_all(Oban.Job)
      SentryTicket.reconcile()
      assert all_enqueued(worker: SentryTicket) == []
      assert %Link{} = again(c.link)
      assert %Incident{ticket_id: "" <> _} = again(row)
    end
  end
end
