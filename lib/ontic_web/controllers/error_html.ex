defmodule OnticWeb.ErrorHTML do
  @moduledoc """
  The pages a browser gets for a request that fails outside LiveView, such
  as a mistyped URL: what happened and the way back to Chief of staff. They
  stand alone, with no look or database behind them, so the browser's own
  light and dark styles draw them.

  See config/config.exs.
  """
  use OnticWeb, :html

  def render("404.html", assigns) do
    page(assigns, "Nothing is at this address.", "Check the address, or go back.")
  end

  def render("500.html", assigns) do
    page(assigns, "Something broke on this page.", "Reload it, or go back.")
  end

  # Any other status reads its name in sentence case.
  def render(template, assigns) do
    message = template |> Phoenix.Controller.status_message_from_template() |> sentence()
    page(assigns, message <> ".", "Go back and try again.")
  end

  defp page(assigns, title, next) do
    assigns = Map.merge(assigns, %{title: title, next: next})

    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="color-scheme" content="light dark" />
        <title>Ontic</title>
        <style>
          body { font-family: system-ui, sans-serif; line-height: 1.5; max-width: 32rem; margin: 18vh auto 0; padding: 0 1.5rem; }
          h1 { font-size: 1.5rem; margin: 0 0 0.5rem; }
          p { margin: 0 0 1rem; }
        </style>
      </head>
      <body>
        <main id="error-page">
          <h1>{@title}</h1>
          <p>{@next}</p>
          <p><a id="error-back" href="/">Back to Chief of staff</a></p>
        </main>
      </body>
    </html>
    """
  end

  defp sentence(text) do
    {first, rest} = String.split_at(text, 1)
    first <> String.downcase(rest)
  end
end
