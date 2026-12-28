defmodule OnticWeb.ErrorHTML do
  @moduledoc """
  The pages a browser gets for a request that fails outside LiveView, such
  as a mistyped URL: what happened and the way back to Home. They
  stand alone, with no look or database behind them, so the browser's own
  light and dark styles draw them.

  A page asked for while Ontic stops, or while its database does not answer, waits: it
  asks `/up` (`OnticWeb.Restarting`) and loads itself again once that says yes. When the
  database was the cause and the page breaks again within a minute, it is the page after
  all. Then it stands still and says what a broken page says.

  See config/config.exs.
  """
  use OnticWeb, :html

  alias OnticWeb.Restarting

  @broken "Something broke on this page."
  @reload "Reload it, or go back."

  # Every 2 seconds, and after a minute every 10. A form is not sent a second time.
  @wait """
  (() => {
    const page = document.getElementById("error-page")
    const key = "ontic-loaded-again"
    const again = Date.now() - Number(sessionStorage.getItem(key)) < 60000
    if (page.dataset.cause === "database" && again) {
      document.getElementById("error-waiting").hidden = true
      document.getElementById("error-broken").hidden = false
      return
    }
    let asked = 0
    const ask = async () => {
      const up = await fetch("/up", {cache: "no-store", signal: AbortSignal.timeout(5000)})
        .then(answer => answer.status === 204, () => false)
      if (!up) return setTimeout(ask, ++asked < 30 ? 2000 : 10000)
      sessionStorage.setItem(key, Date.now())
      if (page.dataset.method === "GET") location.reload()
      else location.replace("/")
    }
    setTimeout(ask, 1000)
  })()
  """

  def render("404.html", assigns) do
    page(assigns, "Nothing is at this address.", "Check the address, or go back.")
  end

  def render("503.html", assigns), do: waiting(assigns, :stopping)

  def render("500.html", assigns) do
    case Restarting.cause(assigns[:reason]) do
      :page -> page(assigns, @broken, @reload)
      cause -> waiting(assigns, cause)
    end
  end

  # Any other status reads its name in sentence case.
  def render(template, assigns) do
    message = template |> Phoenix.Controller.status_message_from_template() |> sentence()
    page(assigns, message <> ".", "Go back and try again.")
  end

  defp page(assigns, title, next) do
    assigns = assigns |> Map.merge(%{title: title, next: next}) |> Map.put_new(:__changed__, nil)

    ~H"""
    <.document>
      <main id="error-page">
        <.words title={@title} next={@next} />
      </main>
    </.document>
    """
  end

  defp waiting(assigns, cause) do
    {title, next} =
      case cause do
        :stopping -> {"Ontic is restarting.", "This page opens by itself in a moment."}
        :database -> {"Ontic can't reach its database.", "This page opens by itself once it can."}
      end

    assigns = %{
      __changed__: nil,
      title: title,
      next: next,
      cause: cause,
      method: assigns.conn.method,
      broken: @broken,
      reload: @reload,
      wait: @wait
    }

    ~H"""
    <.document>
      <main id="error-page" data-cause={@cause} data-method={@method}>
        <div id="error-waiting" role="status">
          <h1>{@title}</h1>
          <p>{@next}</p>
          <noscript>
            <p>Reload it in a moment.</p>
          </noscript>
        </div>
        <div id="error-broken" hidden>
          <.words title={@broken} next={@reload} />
        </div>
      </main>
      <script>
        <%= raw(@wait) %>
      </script>
    </.document>
    """
  end

  attr :title, :string, required: true
  attr :next, :string, required: true

  defp words(assigns) do
    ~H"""
    <h1>{@title}</h1>
    <p>{@next}</p>
    <p><a id="error-back" href="/">Back to Home</a></p>
    """
  end

  slot :inner_block, required: true

  defp document(assigns) do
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
        {render_slot(@inner_block)}
      </body>
    </html>
    """
  end

  defp sentence(text) do
    {first, rest} = String.split_at(text, 1)
    first <> String.downcase(rest)
  end
end
