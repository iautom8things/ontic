defmodule OnticWeb.Components.FailureTest do
  # The shared failure state and its Diagnose button as they render.
  use ExUnit.Case, async: true

  @moduletag :web_pages

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Ontic.Diagnose
  alias OnticWeb.Components.Controls
  alias OnticWeb.Live.Diagnose, as: Hook
  alias OnticWeb.ThreadComponents

  @failure %{
    what: "The backfill start on Support triage's handover",
    error: "The backfill did not start. The archive could not be read.",
    at: ~U[2026-12-06 14:03:12Z],
    records: [{"project", "triage"}, {"backfill run", "0193b2"}],
    modules: ["Ontic.Backfill"]
  }

  defp doc(html), do: LazyHTML.from_fragment(html)
  defp has?(doc, selector), do: LazyHTML.query(doc, selector) |> Enum.any?()

  defp text(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  defp token(doc, selector) do
    [token] = doc |> LazyHTML.query(selector) |> LazyHTML.attribute("phx-value-failure")
    token
  end

  @tag spec: "ontic.web.shell.req.failure_states"
  test "a failure draws its title, the message as an alert, the page's Retry, then Ask Operator" do
    assigns = %{failure: @failure}

    html =
      rendered_to_string(~H"""
      <Controls.failure id="f" failure={@failure}>
        <:title>Slack, #support-triage</:title>
        Failed at 14:03: the archive could not be read.
        <:retry><button id="f-retry" type="button">Retry</button></:retry>
      </Controls.failure>
      """)

    doc = doc(html)
    assert has?(doc, "#f[data-failure] #f-title")
    assert LazyHTML.text(LazyHTML.query(doc, "#f-title")) =~ "Slack, #support-triage"
    assert has?(doc, "#f-message[role=alert].text-stuck-ink .hero-exclamation-circle-mini")
    assert LazyHTML.text(LazyHTML.query(doc, "#f-message")) =~ "the archive could not be read"

    assert doc |> LazyHTML.query("#f button") |> LazyHTML.attribute("id") ==
             ["f-retry", "f-diagnose"]

    assert has?(doc, "#f-diagnose[phx-click=diagnose][type=button]")
    assert Hook.verify(token(doc, "#f-diagnose")) == {:ok, Diagnose.failure(@failure)}
    assert Hook.verify("not-a-token") == :error
    assert Hook.verify(nil) == :error
  end

  @tag spec: ["ontic.web.shell.req.diagnose_thread", "ontic.web.threads.req.entries_and_chips"]
  test "a thread draws a failure's brief folded to what failed and the error, the rest behind Show brief" do
    brief = Diagnose.brief(@failure, [])
    entry = %{id: "you-s-1", type: :you, text: brief, at: nil, queued: false}
    doc = (&ThreadComponents.entry/1) |> render_component(%{entry: entry}) |> doc()

    assert has?(doc, "details#you-s-1-brief[data-brief]")
    refute has?(doc, "details#you-s-1-brief[open]")
    assert text(doc, "#you-s-1-brief-what") == "Failure: " <> @failure.what
    assert text(doc, "#you-s-1-brief-error") == @failure.error
    assert text(doc, "#you-s-1-brief-text") == brief

    plain = %{entry | text: "What failed: nothing, I am asking."}
    doc = (&ThreadComponents.entry/1) |> render_component(%{entry: plain}) |> doc()
    refute has?(doc, "[data-brief]")
  end

  @tag spec: "ontic.web.shell.req.instances_page"
  test "a failure on a peer carries its machine through Diagnose into the brief" do
    failure = Map.put(@failure, :host, "annex")
    doc = (&Controls.diagnose/1) |> render_component(%{id: "d", failure: failure}) |> doc()

    assert {:ok, %{host: "annex"} = signed} = Hook.verify(token(doc, "#d"))
    assert Diagnose.brief(signed, []) =~ "Machine: annex, a peer of this one"
    refute Diagnose.brief(@failure, []) =~ "Machine:"
    refute Diagnose.message_id(failure) == Diagnose.message_id(@failure)
  end
end
