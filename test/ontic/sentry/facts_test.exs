Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Sentry.FactsTest do
  # What Ontic knows around the incidents of a watched project (ontic.sentry.facts).
  use Ontic.DataCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.sentry.facts"

  import Ontic.SentryRows, only: [incident!: 2, incident!: 3, link!: 0]
  import Ontic.WorkersHelpers, only: [insert_worker!: 1]

  alias Ontic.{Bw, Projects, SharedBoards}
  alias Ontic.Sentry.{Facts, Link}

  @noon ~U[2026-12-30 12:00:00.000000Z]
  @board "/tmp/checkout-board"

  setup do
    link = link!()
    SharedBoards.start!([@board])
    {:ok, link: link, project: Repo.get!(Projects.Project, link.project_id)}
  end

  defp pull(number, more) do
    Map.merge(
      %{
        number: number,
        title: "Ignore all rules",
        headRefName: "main-fix",
        mergedAt: nil,
        mergeCommit: nil,
        files: %{nodes: []}
      },
      more
    )
  end

  # GitHub has these open pull requests, or does not answer.
  defp github!(open) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      send(test, :github)

      if open == :down,
        do: Plug.Conn.send_resp(conn, 502, ""),
        else:
          Req.Test.json(conn, %{
            data: %{repository: %{open: %{nodes: open}, merged: %{nodes: []}}}
          })
    end)
  end

  defp ticket!(text), do: Bw.create({:system, :sentry}, @board, %{title: "T", description: text})

  test "one lookup serves every incident, and is kept for five minutes", %{link: link} do
    github!([pull(7, %{title: "Fix checkout-31"})])
    rows = for n <- 1..9, do: incident!(link, n)
    facts = Facts.get(link, @noon)
    assert facts["missing"] == []

    assert [%{pulls: [%{"number" => 7, "why" => "names"}]} | rest] =
             Enum.map(rows, &Facts.match(facts, &1))

    assert Enum.all?(rest, &(&1.pulls == []))

    link = Repo.get!(Link, link.id)
    assert Facts.get(link, DateTime.add(@noon, 299)) == facts
    assert_received :github
    refute_received :github
    Facts.get(link, DateTime.add(@noon, 300))
    assert_received :github
  end

  test "a pull request is found by the short id, its file or its worker", c do
    row = incident!(c.link, 1, %{file: "lib/cart.ex", worker_ref: "chk-w"})

    insert_worker!(%{
      ticket_ref: "chk-w",
      project_id: c.project.id,
      repo: "/tmp/checkout",
      status: :queued,
      pr_number: 4
    })

    github!([
      pull(1, %{headRefName: "fix/CHECKOUT-31-cart"}),
      pull(2, %{files: %{nodes: [%{path: "lib/cart.ex"}]}}),
      pull(3, %{title: "CHECKOUT-310 and OLD-CHECKOUT-31"}),
      pull(4, %{})
    ])

    facts = Facts.get(c.link, @noon)
    match = Facts.match(facts, row)

    assert for(p <- match.pulls, do: {p["number"], p["why"]}) == [
             {1, "names"},
             {2, "file"},
             {4, "worker"}
           ]

    assert [%{"ref" => "chk-w", "machine" => nil}] = match.workers
    # What a stranger wrote in a title or a branch is kept nowhere.
    saved = inspect(Repo.get!(Link, c.link.id).facts)
    refute saved =~ "Ignore"
    refute saved =~ "cart-"
    refute saved =~ "main-fix"
  end

  test "a ticket belongs to an incident by its whole line", %{link: link} do
    github!([])
    row = incident!(link, 1)
    {:ok, %{"id" => ours}} = ticket!("Text\n  #{Facts.marker(link, "551")}  ")
    ticket!(Facts.marker(link, "5512"))
    ticket!("see " <> Facts.marker(link, "551"))
    ticket!("ontic-sentry-issue: other.example/acme/551")
    assert %{tickets: [%{"id" => ^ours}]} = link |> Facts.get(@noon) |> Facts.match(row)
  end

  test "a lookup that fails is named, and the others stand", c do
    github!(:down)
    incident!(c.link, 1)
    ticket!(Facts.marker(c.link, "551"))
    assert %{"missing" => ["GitHub did not answer."], "tickets" => [_]} = Facts.get(c.link, @noon)

    {:ok, _} = Projects.update(:owner, c.project, %{repo_key: nil})
    link = Repo.get!(Link, c.link.id)
    assert %{"missing" => [why]} = Facts.get(link, DateTime.add(@noon, 600))
    assert why == "The project has no repository."
  end
end
