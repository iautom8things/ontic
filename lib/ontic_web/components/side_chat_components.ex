defmodule OnticWeb.Components.SideChatComponents do
  @moduledoc """
  The `/btw` side chat drawer (ontic.web.threads.req.side_chat): a side
  question about the thread, asked and answered beside it without adding
  to it. On the desk it slides over the page from the right; on the phone
  it is a sheet over the thread at the 64 percent detent, which drags to
  92. It lists each question with its answer as it streams in, takes
  follow-up questions in its own field, which empties once the side chat
  takes each one, and Close ends the side chat
  (`side:close`). `OnticWeb.ThreadLive.SideChat` holds its view.
  """
  use OnticWeb, :html

  alias OnticWeb.ThreadComponents
  alias OnticWeb.Markdown

  @doc "The drawer for a side chat `view` (`Ontic.Runtime.SideChat.view/0`)."
  attr :view, :map, required: true

  def side_chat_drawer(assigns) do
    assigns =
      assign(assigns,
        busy?: assigns.view.status in [:starting, :thinking],
        closed?: assigns.view.status in [:error, :ended]
      )

    ~H"""
    <.sheet
      id="side-chat"
      close={JS.push("side:close")}
      desk={:drawer}
      detents={[:medium, :large]}
      focus="#side-chat-input"
      pad={false}
      role="dialog"
      aria-labelledby="side-chat-title"
    >
      <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
        <.icon name="hero-chat-bubble-left-ellipsis-mini" class="size-4.5 shrink-0 text-icon" />
        <div class="min-w-0 flex-1">
          <h2 id="side-chat-title" class="truncate text-body leading-body-sm font-semibold text-ink">
            Side chat
          </h2>
          <p class="truncate text-caption text-graphite">
            Nothing here goes into the thread.
          </p>
        </div>
        <.icon_button
          id="side-chat-close"
          icon="hero-x-mark"
          label="Close side chat"
          phx-click="side:close"
          class="-my-2 -mr-2"
        />
      </header>
      <div
        id="side-chat-body"
        class="grid min-h-0 min-w-0 flex-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 pt-3 pb-3"
      >
        <p :if={@view.turns == [] and !@closed?} id="side-chat-empty" class="text-meta text-graphite">
          Ask anything about this thread. The answer shows here.
        </p>
        <article
          :for={turn <- @view.turns}
          id={"side-chat-" <> turn.id}
          data-status={turn.status}
          class="grid min-w-0 gap-2"
        >
          <p class="flex min-w-0 items-start gap-2 text-body-sm font-semibold text-ink">
            <.who actor={:owner} />
            <span class="min-w-0 wrap-anywhere">{turn.question}</span>
          </p>
          <div
            :if={turn.answer != ""}
            id={"side-chat-" <> turn.id <> "-answer"}
            class={[
              "md-prose min-w-0 text-body-sm wrap-anywhere",
              turn.status == :failed && "text-graphite"
            ]}
          >
            {raw(Markdown.to_html(turn.answer, from: OnticWeb.PageLinks.from()))}
          </div>
          <p
            :if={turn.answer == "" and turn.status == :thinking}
            id={"side-chat-" <> turn.id <> "-thinking"}
            class="flex items-center gap-2 text-meta text-graphite"
          >
            <span class="o-live-dot size-2 rounded-round bg-live shadow-glow-live" aria-hidden="true">
            </span>
            Thinking
          </p>
        </article>
        <.failure
          :if={@view.status == :error && @view[:failure]}
          id="side-chat-error"
          failure={@view.failure}
        >
          {@view.error}
        </.failure>
        <.refusal :if={@view.status == :error && !@view[:failure]} id="side-chat-error">
          {@view.error}
        </.refusal>
        <p :if={@view.status == :ended} id="side-chat-ended" class="text-meta text-graphite">
          This side chat ended. Ask again to start a new one.
        </p>
      </div>
      <ThreadComponents.composer
        size={:compact}
        slug="side-chat"
        field_name="question"
        submit="side:ask"
        accepted="side:asked"
        placeholder={if(@busy?, do: "Wait for the answer", else: "Ask a side question")}
        off={(@busy? && "Wait for the answer") || nil}
      />
    </.sheet>
    """
  end
end
