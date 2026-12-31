defmodule OnticWeb.SettledDecisionTest do
  # A decision that is over still says what was asked, with nothing left to answer.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Ontic.Holds.Hold
  alias OnticWeb.ObjectComponents

  @moduletag :web_threads
  @moduletag spec: "ontic.web.threads.req.settled_decision"

  @ref "h-7"

  defp hold(attrs) do
    payload = %{
      "topic" => "Rounding",
      "question" => "Round each line or only the total?",
      "impact" => "Old invoices stay as they are.",
      "recommendation" => "Only the total, it matches the bank.",
      "options" => [
        %{"label" => "Only the total", "summary" => "One cent off at most."},
        %{"label" => "Each line"}
      ],
      "about" => [%{"kind" => "link", "name" => "The plan", "url" => "https://example.com/plan"}]
    }

    {more, attrs} = Map.pop(attrs, :payload, %{})
    now = ~U[2026-12-30 09:00:00.000000Z]

    struct!(
      %Hold{id: Ecto.UUID.generate(), ref: @ref, kind: :decision_ask, inserted_at: now},
      Map.merge(%{updated_at: now, payload: Map.merge(payload, more)}, attrs)
    )
  end

  defp card(attrs) do
    (&ObjectComponents.object/1)
    |> render_component(entry: %{type: :hold, hold: hold(attrs), who: "Chat"}, thread: nil)
    |> LazyHTML.from_fragment()
  end

  defp text(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.replace(~r/\s+/, " ")

  # The id of a part of the card.
  defp part(name), do: "#decision-ask-#{@ref}-#{name}"

  defp decision(words), do: %{status: :approved, payload: %{"decision" => words}}

  test "it shows the whole question, and all options with the chosen one marked" do
    decided = decision(%{"choice" => "Each line", "note" => "From January.\nNot before."})
    doc = card(Map.put(decided, :result, "Decided: Each line. Note: From January. ([[f-1]])."))

    assert text(doc, part("receipt")) =~ "Decided: Each line"
    assert text(doc, part("receipt-said")) =~ "Your note: From January. Not before."
    assert text(doc, part("prompt")) =~ "Asked"

    for {name, words} <- [
          {"question", "Round each line or only the total?"},
          {"impact", "Old invoices stay as they are."},
          {"recommendation", "Only the total, it matches the bank."},
          {"about", "The plan"},
          {"options", "One cent off at most."}
        ],
        do: assert(text(doc, part(name)) =~ words)

    assert text(doc, part("options") <> " [data-chosen]") =~ "Each line Your choice"
    refute text(doc, part("options") <> " [data-chosen]") =~ "Only the total"

    # Nothing to press but what it shows.
    assert Enum.empty?(LazyHTML.query(doc, "button, textarea, input"))
  end

  test "an answer in their own words stands with the options" do
    doc = card(decision(%{"choice" => "Ask the bank first", "own" => true}))
    assert text(doc, "[data-chosen]") =~ "Your own answer Ask the bank first"
    assert text(doc, part("options")) =~ "Only the total"
  end

  test "one that was dismissed or withdrawn shows its question, and nothing as chosen" do
    for {status, result, words} <- [
          {:denied, "Denied (Not now).", "Not now"},
          {:withdrawn, "Answered in chat.", "Answered in chat."}
        ] do
      doc = card(%{status: status, result: result})
      assert text(doc, part("receipt")) =~ words
      assert text(doc, part("question")) =~ "Round each line"
      assert text(doc, part("options")) =~ "Each line"
      assert Enum.empty?(LazyHTML.query(doc, "[data-chosen]"))
    end
  end

  test "a result that only begins as an option does is an answer in their own words" do
    for {said, chosen} <- [
          {"Each line, but only from March ([[f-1]]).",
           "Your own answer Each line, but only from March"},
          {"Each line. Note: From March ([[f-1]]).", "Each line Your choice"},
          {"Each line.", "Each line Your choice"}
        ] do
      doc = card(%{status: :approved, result: "Decided: " <> said})
      assert doc |> text(part("options") <> " [data-chosen]") |> String.trim() == chosen
    end
  end

  test "an old one leaves out what it lacks, and its result says what was chosen" do
    none = %{"impact" => nil, "recommendation" => nil, "about" => nil}
    result = "Decided: Only the total ([[f-1]])."
    doc = card(%{status: :approved, result: result, payload: none})
    assert text(doc, "[data-chosen]") =~ "Only the total"

    for name <- ~w(impact recommendation about),
        do: assert(Enum.empty?(LazyHTML.query(doc, part(name))))
  end
end
