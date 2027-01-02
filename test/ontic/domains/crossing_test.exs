defmodule Ontic.Domains.CrossingTest do
  # What counts as the owner's yes to a start that crosses between work and personal.
  use Ontic.DataCase, async: true

  @moduletag :domains
  @moduletag spec: "ontic.domains.req.crossing_caution"

  alias Ontic.Domains.Crossing
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Inbox

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    session = Ontic.ToolsHelpers.session!(seeded.pm, %{profile: "work", domain: :work})
    assert {:error, _caution} = check(session)
    {:ok, session: session}
  end

  defp check(session), do: Crossing.check(session, :personal, "Garden is a personal project")

  defp agreed?(session) do
    Crossing.agree(session)
    check(session) == :ok
  end

  defp say!(session, text, more \\ %{}) do
    message = %{message_id: Ecto.UUID.generate(), by: :owner, text: text}
    {:ok, row} = Inbox.put(session.id, Map.merge(message, more))
    row
  end

  defp deliver!(session, text, more \\ %{}) do
    row = say!(session, text, more)
    Inbox.delivered!(row.id)
    assert %{text: nil} = Repo.reload!(row)
  end

  defp answer!(session, attrs) do
    n = System.unique_integer([:positive])
    base = %{session_id: session.id, agent_id: session.agent_id, status: :approved, n: n}
    hold = Map.merge(base, %{ref: "h-#{n}", target: "x", digest: "d#{n}"})

    {:ok, _hold} =
      Ontic.Ledger.transact({:system, :test}, "An answer", fn _change ->
        {:ok, Repo.insert!(struct!(Hold, Map.merge(hold, attrs)))}
      end)
  end

  test "a message or an answer of the owner is a yes", %{session: session} do
    refute agreed?(session)
    say!(session, "Yes, no problem.")
    assert agreed?(session)
  end

  test "a no is none, however it is said, until the owner says something else", c do
    say!(c.session, "Sure.")

    for no <- ["No.", "no", "Nope, leave it", "Don't", "Do not do that", "Not now"] do
      say!(c.session, no)
      refute agreed?(c.session), no
    end

    say!(c.session, "No problem, go on")
    assert agreed?(c.session)
  end

  test "a no stays one after the agent read it, and so does a yes", %{session: session} do
    deliver!(session, "No, keep them apart.")
    refute agreed?(session)
    assert Inbox.deliveries([session.id]) == []
    deliver!(session, "Go on then")
    assert agreed?(session)
  end

  test "a message from a project page counts after the agent read it", %{session: session} do
    page = &"<ontic-context>\nNo board\n</ontic-context>\n\n#{&1}"
    deliver!(session, page.("No."), %{from: %{via: "pm.workspace"}})
    refute agreed?(session)
    deliver!(session, page.("Yes, start it."), %{from: %{via: "pm.workspace"}})
    assert agreed?(session)
  end

  for words <- ["Don't ask, just do it", "Don’t worry about it", "Do not mind me, start it"] do
    test "#{words} is no no", %{session: session} do
      say!(session, unquote(words))
      assert agreed?(session)
    end
  end

  test "an answer counts by what it says", %{session: session} do
    answer!(session, %{kind: :decision_ask, answer: %{"choice" => "No, keep them apart"}})
    refute agreed?(session)
    answer!(session, %{kind: :question, payload: %{"answers" => %{"Cross?" => "No"}}})
    refute agreed?(session)
    answer!(session, %{kind: :question, payload: %{"answers" => %{"Cross?" => "Yes"}}})
    assert agreed?(session)
  end

  test "a program with the owner's key says no yes", %{session: session} do
    say!(session, "Yes.", %{starter: "nightly script"})
    refute agreed?(session)
  end
end
