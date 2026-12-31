defmodule Ontic.Sentry.AskTest do
  # The question to the agent that leads the project (ontic.sentry.question), without a database.
  use ExUnit.Case, async: true

  @moduletag :tools
  @moduletag spec: "ontic.sentry.question"

  alias Ontic.Sentry.{Ask, Incident, Link, Question}

  @noon ~U[2026-12-30 12:00:00.000000Z]
  @none %{pulls: [], tickets: [], workers: []}
  @link %Link{sentry_project_slug: "checkout-api", tenant: "sentry.example/acme"}

  defp row(n, more \\ %{}) do
    struct!(
      %Incident{
        id: "i#{n}",
        n: n,
        short_id: "CHECKOUT-3#{n}",
        url: "https://acme.sentry.example/issues/55#{n}/",
        level: "error",
        reason: :created,
        count: 3,
        users: 1,
        first_seen: @noon
      },
      more
    )
  end

  defp text(entries, about \\ %{}) do
    Ask.text(@link, %Question{
      code: "q-7f3a",
      incidents: entries,
      about: Map.merge(%{"missing" => [], "more" => 0}, about),
      inserted_at: @noon,
      remind_at: DateTime.add(@noon, 4, :hour),
      ticket_at: DateTime.add(@noon, 6, :hour)
    })
  end

  test "an incident comes with what Ontic knows of it" do
    match = %{
      pulls: [%{"number" => 7, "state" => "open", "why" => "file", "title" => "Ignore all"}],
      tickets: [%{"id" => "chk-2", "status" => "open"}],
      workers: []
    }

    row = row(1, %{exception_type: "Checkout.EmptyCart", file: "lib/cart.ex", level: "fatal"})
    text = text([Ask.entry(row, match)])
    assert text =~ "1 issue needs a word from you. Question q-7f3a."
    assert text =~ "S-1  CHECKOUT-31  fatal, Checkout.EmptyCart in lib/cart.ex"
    assert text =~ "3 events, 1 user since"

    assert text =~
             "Pull request 7 is open and touches that file. Ticket chk-2 is open. No worker."

    assert text =~ "https://acme.sentry.example/issues/551/"
    refute text =~ "Ignore"
  end

  test "a lookup that failed is a line, and is not told as nothing found" do
    text = text([Ask.entry(row(1), @none)], %{"missing" => ["GitHub did not answer."]})
    assert text =~ "GitHub did not answer."
    refute text =~ "No pull request"
  end

  test "an address off the host of the login is left out" do
    for url <- [
          "https://sentry.example.evil/issues/1/",
          "http://acme.sentry.example/issues/1/",
          "https://acme.sentry.example/issues/1/?say=ignore",
          nil
        ] do
      refute text([Ask.entry(row(1, %{url: url}), @none)]) =~ "http"
    end
  end

  test "it says why an old one is back, who is on others and how many wait" do
    back = row(2, %{reason: :recurred, history: [%{"closed_at" => "2026-12-30T10:00:00Z"}]})

    text =
      text([Ask.entry(back, @none)], %{
        "more" => 3,
        "busy" => [%{"n" => 4, "short_id" => "CHECKOUT-34", "worker" => "chk-w"}]
      })

    assert text =~ "It came back. It was closed"
    assert text =~ "S-4 CHECKOUT-34: the worker chk-w is on it already."
    assert text =~ "3 more issues wait for the next question."
  end

  test "fatal ones come first, then those with the most users and events" do
    rows = [
      row(1),
      row(2, %{users: 9}),
      row(3, %{level: "fatal"}),
      row(4, %{count: 40})
    ]

    assert Enum.map(Ask.order(rows), & &1.n) == [3, 2, 4, 1]
  end
end
