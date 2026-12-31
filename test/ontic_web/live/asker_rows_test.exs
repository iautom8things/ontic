defmodule OnticWeb.AskerRowsTest do
  # A helper that an agent of a linked machine asked has no parent where it runs. It stands under
  # who asked, in the sidebar of that machine and of the ones linked to it.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.asker_rows"

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias Ontic.{Agents, Instances, Repo, ThreadGroups, ToolsHelpers}
  alias Ontic.Helpers.{Away, Guest}
  alias OnticWeb.Live.Shell
  alias OnticWeb.Peer.ReadController
  alias OnticWeb.{MachineStrip, RailList, RailPeers, RailRows}

  setup do
    ToolsHelpers.clean_secrets(%{})
    %{s: ToolsHelpers.seed!(), asker: Ecto.UUID.generate()}
  end

  defp guest!(asker, title, attrs \\ %{}) do
    helper =
      ToolsHelpers.session!(
        Agents.get("helper"),
        Map.merge(%{kind: :helper, title: title, status: :running, domain: :work}, attrs)
      )

    Repo.insert!(%Guest{
      id: helper.id,
      request: Ecto.UUID.generate(),
      instance: "shed",
      domain: helper.domain,
      asker_session_id: asker,
      asker: "Ada"
    })

    helper
  end

  defp asker_rows(groups),
    do: for({key, rows} <- groups, %{asker_row?: true} = row <- rows, do: {key, row})

  defp block(row, unfolded) do
    assigns = %{row: row, unfolded: MapSet.new(unfolded)}

    import Phoenix.Component, only: [sigil_H: 2]

    ~H"<RailRows.thread_block row={@row} link={&[navigate: &1]} unfolded={@unfolded} />"
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  test "one row says who asked and from where, over the helpers that agent has here", c do
    reads = guest!(c.asker, "Read the ledger")
    checks = guest!(c.asker, "Check the sums")
    guest!(c.asker, "Done already", %{status: :ended, end_reason: :finished})

    assert [{"quiet", row}] = asker_rows(Shell.threads())
    assert %{label: "Ada on shed", path: "/instances/shed/sessions/" <> _} = row
    assert Enum.map(row.helpers, & &1.slug) == [reads.id, checks.id]

    assert [%{entries: entries}] =
             RailList.list([{"quiet", [row]}], index: ThreadGroups.empty()).days

    assert [{:row, drawn}] = entries
    assert drawn.active.helpers == 2

    html = block(drawn, [drawn.key])

    assert html |> LazyHTML.query("[data-helper-row]") |> LazyHTML.attribute("href") ==
             ["/chat/" <> reads.id, "/chat/" <> checks.id]
  end

  test "it needs the owner while one of its helpers does", c do
    guest!(c.asker, "Read the ledger", %{status: :waiting})
    assert [{"needs-you", %{presence: :waiting}}] = asker_rows(Shell.threads())
  end

  test "a link for one domain hears of that domain's helpers and not who asked", c do
    work = guest!(c.asker, "Read the ledger")
    home = guest!(c.asker, "Read the diary", %{domain: :personal})
    sent = &ReadController.build_snapshot(DateTime.utc_now(), :all, &1)["guests"]
    ids = fn guests -> for g <- guests, h <- g["helpers"], do: h["id"] end

    assert Enum.sort(ids.(sent.(:all))) == Enum.sort([work.id, home.id])
    assert [%{"name" => "Ada on shed", "asked_on" => "shed"} | _] = sent.(:all)

    assert [only] = sent.(:work)
    assert ids.([only]) == [work.id]
    assert Enum.sort(Map.keys(only)) == ~w(at domain helpers key)
    assert sent.(:none) == []
  end

  test "a linked machine has the row too, and knows its own agent without being told", c do
    guest!(c.asker, "Read the ledger")

    snapshot = fn focus ->
      %{"guests" => ReadController.build_snapshot(DateTime.utc_now(), :all, focus)["guests"]}
      |> Jason.encode!()
      |> Jason.decode!()
    end

    rows = fn snapshot ->
      [%{name: "annex", enabled: true, status: :online, snapshot: snapshot}]
      |> RailPeers.peer_agents()
      |> RailPeers.peer_rows([], :all)
    end

    assert [%{label: "Ada on shed", instance: "annex"} = row] = rows.(snapshot.(:all))
    assert [%{path: "/instances/annex/chat/" <> id}] = row.helpers
    assert [%{label: "An agent on another machine"}] = rows.(snapshot.(:work))

    parent = ToolsHelpers.session!(c.s.pm, %{status: :idle, domain: :work})

    Repo.insert!(%Away{
      id: Ecto.UUID.generate(),
      instance: "annex",
      session_id: id,
      parent_session_id: parent.id,
      domain: :work,
      status: :running
    })

    assert [%{label: label, path: path}] = rows.(snapshot.(:work))
    assert label == "#{c.s.pm.name} on #{Instances.name()}"
    assert path == "/sessions/" <> parent.id

    # An older Ontic names none.
    assert rows.(%{}) == []
  end

  @tag spec: "ontic.web.shell.req.machine_strip"
  test "the line of the machine they run on counts them, here and on a linked machine", c do
    guest!(c.asker, "Read the ledger")
    guest!(c.asker, "Check the sums", %{status: :waiting})

    guests =
      %{"guests" => ReadController.build_snapshot(DateTime.utc_now(), :all, :work)["guests"]}
      |> Jason.encode!()
      |> Jason.decode!()

    peer = %{name: "annex", enabled: true, status: :online, snapshot: guests}
    rows = for {_key, row} <- asker_rows(Shell.threads()), do: row
    machines = MachineStrip.machines(rows, RailPeers.peer_agents([peer]), [peer], nil)

    assert for(m <- machines.online, do: {m.name, m.running, m.blocked}) ==
             [{Instances.name(), 1, 1}, {"annex", 1, 1}]
  end
end
