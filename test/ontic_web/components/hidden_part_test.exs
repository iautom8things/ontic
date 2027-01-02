defmodule OnticWeb.HiddenPartTest do
  # An approval card says when the secret screen took a part out of the call it shows.
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Ontic.Holds.Hold
  alias OnticWeb.ObjectComponents

  @moduletag :web_threads

  @line "A part is hidden because it looks like a secret. It still runs. Open the call in the thread to read it."

  defp card(kind, payload) do
    now = ~U[2026-12-30 09:00:00.000000Z]

    hold = %Hold{
      id: Ecto.UUID.generate(),
      ref: "h-7",
      kind: kind,
      tool: "Bash",
      target: payload["command"] || "a call",
      payload: payload,
      inserted_at: now,
      updated_at: now
    }

    (&ObjectComponents.object/1)
    |> render_component(
      entry: %{type: if(kind == :ask, do: :ask, else: :hold), hold: hold, who: "Chat"},
      thread: nil
    )
    |> LazyHTML.from_fragment()
  end

  defp line(doc, id), do: doc |> LazyHTML.query(id) |> LazyHTML.text() |> String.trim()

  for {kind, id} <- [ask: "#ask-h-7-hidden", tool: "#hold-h-7-hidden"] do
    test "a card of kind #{kind} names the hidden part, and only then" do
      {kind, id} = {unquote(kind), unquote(id)}
      assert kind |> card(%{"command" => "deploy --token [redacted]"}) |> line(id) == @line
      assert kind |> card(%{"command" => "deploy --dry-run"}) |> line(id) == ""
    end
  end

  test "an ask with no command names a hidden part of its input" do
    doc = card(:ask, %{"input" => %{"header" => "token [redacted]"}})
    assert line(doc, "#ask-h-7-hidden") == @line
  end
end
