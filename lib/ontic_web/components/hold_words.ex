defmodule OnticWeb.Components.HoldWords do
  @moduledoc """
  The words on a card that waits for the owner (ontic.attention.whole_words).

  `agent_words/1` draws what an agent wrote to them as a chat message reads.
  `exact_words/1` keeps what is sent or run word for word as it is, and never cuts
  it without a button that shows the rest.
  """
  use Phoenix.Component

  import OnticWeb.Components.Controls, only: [disclosure_button: 1]

  alias OnticWeb.Markdown

  attr :id, :string, required: true
  attr :text, :string, required: true
  attr :class, :any, default: "text-body-sm text-ink", doc: "its size and color"

  attr :from, :string,
    default: nil,
    doc: "the linked machine whose agent wrote it, which its links mean"

  @doc "An agent's own words, with their lists, line breaks, bold, code and links."
  def agent_words(assigns) do
    ~H"""
    <div id={@id} class={["md-prose o-card-words wrap-anywhere", @class]}>
      {Phoenix.HTML.raw(Markdown.to_html(@text, id: @id, evidence: false, breaks: true, from: @from))}
    </div>
    """
  end

  attr :text, :string, required: true
  attr :from, :string, default: nil

  @doc "What an agent says of a choice, inside the line that names it, with its links."
  def line_words(assigns) do
    ~H"""
    <span class="o-line-words wrap-anywhere" phx-no-format>{Phoenix.HTML.raw(Markdown.line_html(@text, from: @from))}</span>
    """
  end

  attr :id, :string, required: true
  attr :text, :string, required: true
  attr :class, :any, default: "text-body-sm text-ink", doc: "its size and color"
  attr :lines, :integer, default: 12, doc: "how many lines show at first"
  attr :characters, :integer, default: 1_000, doc: "how many characters show at first"

  @doc "Literal text: its first lines, then Show all."
  def exact_words(assigns) do
    shown =
      assigns.text
      |> String.split("\n")
      |> Enum.take(assigns.lines)
      |> Enum.join("\n")
      |> String.slice(0, assigns.characters)

    assigns = assign(assigns, shown: shown, rest: String.replace_prefix(assigns.text, shown, ""))

    ~H"""
    <div class="grid min-w-0 justify-items-start gap-1">
      <p
        id={@id}
        class={["w-full min-w-0 whitespace-pre-wrap wrap-anywhere", @class]}
        phx-no-format
      >{@shown}<span :if={@rest != ""} id={@id <> "-rest"} class="hidden">{@rest}</span></p>
      <.disclosure_button
        :if={@rest != ""}
        id={@id <> "-all"}
        controls={@id <> "-rest"}
        show="Show all"
        hide="Show less"
        display="inline"
        class="-ml-2"
      />
    </div>
    """
  end
end
