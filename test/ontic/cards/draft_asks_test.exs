defmodule Ontic.Cards.DraftAsksTest do
  # The owner changes a draft by asking on its card, on an invented model: the answer makes a
  # version, never over a later change, and sends nothing.
  # async: false -- opens holds, whose numbers two tests at once wait for on Postgres
  use Ontic.DataCase, async: false

  import Ontic.RuntimeCase, only: [eventually: 1]
  import Ontic.ToolsHelpers, only: [seed!: 0, session!: 2]

  alias Ontic.{Attention, Holds, Ledger, Repo, TestEnv}
  alias Ontic.Cards.{Ask, Asks}
  alias Ontic.Holds.{Draft, Hold}

  @moduletag :attention
  @moduletag spec: "ontic.attention.draft_asks"

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    {:ok, session: session!(seed!().pm, %{})}
  end

  # A draft of a local mount, which needs no mcpd to change.
  defp draft!(session, more \\ %{}) do
    n = System.unique_integer([:positive]) + 900_000

    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "A draft", fn _change ->
        {:ok,
         Repo.insert!(
           struct!(
             %Hold{
               n: n,
               ref: Hold.ref(n),
               kind: :draft,
               backend: "local",
               status: Hold.initial_status("local"),
               tool: "slack_post_message",
               target: "#harbor",
               payload: %{"kind" => "slack_message", "to" => "C1", "body" => "It ships Thursday."},
               agent_id: session.agent_id,
               session_id: session.id,
               project_id: session.project_id
             },
             more
           )
         )}
      end)

    hold
  end

  # The model answers with `answer`, a map or a function that gives one.
  defp ask!(hold, answer, opts \\ []) do
    test = self()

    TestEnv.put(Asks,
      runner: fn _pick, system, input ->
        send(test, {:asked, system, input})
        answer = if is_function(answer), do: answer.(), else: answer
        {:ok, %{text: Jason.encode!(answer), usage: %{}}}
      end
    )

    id = "hold-" <> hold.ref
    row = Attention.row(Attention.state(cards: [], fleet: false, agents: false), id)
    {:ok, ask} = Asks.ask(row, "Friday, please.", opts)
    eventually(fn -> Repo.reload!(ask).status != :thinking end)
    Repo.reload!(ask)
  end

  defp friday, do: %{reply: "It says Friday now.", changes: %{body: "It ships Friday."}}

  test "an answer makes a version that waits, with the agent's text to go back to", c do
    hold = draft!(c.session)
    assert %Ask{status: :done, revision: 1, reply: "It says" <> _} = ask!(hold, friday())

    assert %{status: :pending, revision: 1, payload: %{"body" => "It ships Friday."}} =
             Holds.get(hold.ref)

    assert [%{by: :agent}, %{by: :card, actor: "ontic-user"}] = Draft.versions(hold)

    assert_received {:asked, system, input}
    assert system =~ ~s("changes")
    assert Jason.decode!(input)["card"] =~ ~s("texts":{"body":"It ships Thursday."})
  end

  test "a change by hand that came later stays, and the suggested text is kept", c do
    hold = draft!(c.session)

    ask =
      ask!(hold, fn ->
        {:ok, _} = Draft.revise(hold.ref, "ontic-user", 0, %{"body" => "By hand."})
        friday()
      end)

    assert %Ask{status: :done, revision: nil, changes: %{"body" => "It ships Friday."}} = ask
    assert %{revision: 1, payload: %{"body" => "By hand."}} = Holds.get(hold.ref)
  end

  test "a question that was stopped changes nothing", c do
    hold = draft!(c.session)

    assert %Ask{status: :stopped, revision: nil, changes: nil} =
             ask!(hold, fn ->
               Asks.stop("hold-" <> hold.ref)
               friday()
             end)

    assert Holds.get(hold.ref).revision == 0
  end

  test "a draft they decided meanwhile keeps its text", c do
    hold = draft!(c.session)

    assert %Ask{status: :done, revision: nil} =
             ask!(hold, fn ->
               {:ok, _} = Attention.deny_draft(hold.ref, "ontic-user")
               friday()
             end)

    assert %{status: :denied, revision: 0, payload: %{"body" => "It ships Thursday."}} =
             Holds.get(hold.ref)
  end

  test "only fields of the draft that can change are taken", c do
    hold = draft!(c.session)
    changes = %{to: "C2", kind: "jira_create", summary: "New", body: 7}
    assert %Ask{status: :done, changes: nil} = ask!(hold, %{reply: "Done.", changes: changes})

    assert %{revision: 0, payload: %{"to" => "C1", "kind" => "slack_message"}} =
             Holds.get(hold.ref)

    # An answer in words alone changes nothing either.
    assert %Ask{status: :done, changes: nil} = ask!(hold, %{reply: "It means Thursday."})
    assert Holds.get(hold.ref).revision == 0
  end

  test "a draft whose text cannot change is asked about, and never changed", c do
    hold = draft!(c.session, backend: "mcpd", status: :pending)
    assert %Ask{status: :done, changes: nil, revision: nil} = ask!(hold, friday())
    assert_received {:asked, system, _input}
    refute system =~ ~s("changes")
    assert Holds.get(hold.ref).revision == 0
  end

  test "a key in the new text is taken out before it is kept", c do
    hold = draft!(c.session)
    Ontic.ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
    ask = ask!(hold, %{reply: "Here.", changes: %{body: "Use ghp_ now."}})
    assert ask.changes == %{"body" => "Use [redacted] now."}
    assert Holds.get(hold.ref).payload["body"] == "Use [redacted] now."
  end

  test "a linked machine that asks is named as the one who changed it", c do
    hold = draft!(c.session)
    assert %Ask{revision: 1} = ask!(hold, friday(), by: "peer:annex")
    assert [_, %{by: :card, actor: "ontic-peer-annex"}] = Draft.versions(hold)
  end
end
