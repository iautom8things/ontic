defmodule OnticWeb.AskSheet do
  @moduledoc """
  A small window that sends one message about a thing on a page to the agent that owns it,
  without leaving the page (ontic.web.shell.req.ask_about).

  `ask_button/1` draws the button beside any subject:

    * `about`: what it is, such as `"pull request acme/ledger #41"`
    * `title`: its own title, when it has one apart from `about`
    * `link`: where it is
    * `hint`: the question an empty field sends
    * `facts`: its state in short lines, as the page shows it now
    * `to`: its owner as `%{name: _, slug: _}`, and `instance` for one of a linked machine
    * `project` and `domain`: where a new thread starts when `to` has no slug

  Everything travels with the click, so the message says what the owner saw when they opened the
  window. It goes the way a message typed in that thread goes: `OnticWeb.ThreadLive.Delivery`
  here, `Ontic.Fleet.Remote.thread_action/4` to a linked machine, and
  `OnticWeb.ThreadLive.Kept` while that machine is out of reach. The unsent text stays in the
  browser for each subject. The component is on every page as `#shell-ask`.
  """
  use OnticWeb, :live_component

  alias Ontic.Fleet.{Reach, Remote, Store}
  alias Ontic.{Projects, Threads}
  alias OnticWeb.ThreadLive.{Delivery, Kept, Thread}

  @id "shell-ask"

  ## The button

  attr :id, :string, required: true
  attr :subject, :map, required: true

  attr :beside, :string,
    default: nil,
    doc: "the DOM id of its row, which the window leaves in sight"

  attr :class, :any, default: nil

  def ask_button(assigns) do
    ~H"""
    <.icon_button
      id={@id}
      icon="hero-chat-bubble-left-ellipsis"
      label={"Ask about " <> @subject.about}
      aria-haspopup="dialog"
      phx-click={
        JS.push("open",
          target: "##{shell_id()}",
          value: %{subject: @subject, from: @id, beside: @beside || @id}
        )
      }
      class={@class}
    />
    """
  end

  defp shell_id, do: @id

  ## The window

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, subject: nil)}

  @impl Phoenix.LiveComponent
  def handle_event(
        "open",
        %{"subject" => %{"about" => about} = subject, "from" => from, "beside" => beside},
        socket
      )
      when is_binary(about) do
    {:noreply,
     assign(socket,
       subject: subject,
       from: from,
       beside: beside,
       to: subject["to"] || %{},
       message_id: Ecto.UUID.generate(),
       state: :writing,
       form_error: nil
     )}
  end

  def handle_event("close", _params, socket), do: {:noreply, assign(socket, subject: nil)}

  def handle_event("send", %{"text" => typed}, %{assigns: %{state: :writing}} = socket) do
    %{subject: subject, to: to, message_id: mid} = socket.assigns
    text = message(typed, subject)

    {:noreply,
     socket
     |> assign(state: :sending, form_error: nil)
     |> start_async({:send, mid}, fn -> send_to(to, subject, mid, text) end)}
  end

  def handle_event("send", _params, socket), do: {:noreply, socket}

  # The window may show another subject by now. The message is in its thread either way.
  @impl Phoenix.LiveComponent
  def handle_async({:send, mid}, result, %{assigns: %{message_id: mid}} = socket) do
    case result do
      {:ok, {:sent, to, words}} ->
        {:noreply,
         socket
         |> assign(state: {:sent, words, path(to)}, to: to)
         |> push_event("ask:sent", %{about: socket.assigns.subject["about"]})}

      {:ok, {:refused, to, words}} ->
        {:noreply, assign(socket, state: :writing, to: to, form_error: words)}

      {:exit, _reason} ->
        {:noreply,
         assign(socket, state: :writing, form_error: "That did not finish. Send it again.")}
    end
  end

  def handle_async({:send, _mid}, _result, socket), do: {:noreply, socket}

  ## Sending

  @doc "The message as its owner gets it: the words, then what they are about."
  @spec message(String.t(), map()) :: String.t()
  def message(typed, subject) do
    said = if String.trim(typed) == "", do: subject["hint"], else: String.trim(typed)
    title = line(subject["title"])

    about = [
      "About " <> line(subject["about"]) <> if(title == "", do: "", else: ", titled \"#{title}\""),
      line(subject["link"]),
      Enum.map_join(List.wrap(subject["facts"]), "\n", &line/1)
    ]

    said <> "\n\n" <> (about |> Enum.reject(&(&1 == "")) |> Enum.join("\n"))
  end

  # A title comes from outside, so it stays one short line inside its quotes.
  defp line(text) when is_binary(text) do
    text
    |> String.replace(~r/[\x00-\x1f\x7f"\s]+/u, " ")
    |> String.trim()
    |> String.slice(0, 300)
  end

  defp line(_none), do: ""

  # The owner is gone or never was, so a new thread in the project takes the message. It is
  # the receiver from then on, and a second try does not start another.
  defp send_to(%{"slug" => slug} = to, _subject, mid, text) when is_binary(slug),
    do: deliver(to, mid, text)

  defp send_to(to, subject, mid, text) do
    case start(to["instance"], subject) do
      {:ok, slug} ->
        deliver(Map.merge(to, %{"slug" => slug, "name" => "A new thread"}), mid, text)

      {:error, words} ->
        {:refused, to, words}
    end
  end

  defp deliver(%{"instance" => instance, "slug" => slug} = to, mid, text)
       when is_binary(instance) do
    place = {instance, slug}

    if Remote.down?(Store.get(instance) || %{}) or Kept.waiting?(place) do
      keep(to, place, mid, text)
    else
      case Remote.thread_action(instance, slug, :send, %{"text" => text, "message_id" => mid}) do
        {:ok, _answer} -> {:sent, to, "#{name(to)} has your message."}
        {:error, why} when why in [:offline, :timeout, :updating] -> keep(to, place, mid, text)
        {:error, {why, words}} when why in [:refused, :closed] -> {:refused, to, words}
        {:error, _other} -> {:refused, to, "#{instance} did not take it. Send it again."}
      end
    end
  end

  defp deliver(%{"slug" => slug} = to, mid, text) do
    with %Thread{} = thread <- Thread.load(slug),
         {:ok, outcome, _session} <- Delivery.send(thread, mid, text) do
      if outcome == :kept,
        do: {:sent, to, "#{name(to)} gets your message after the update."},
        else: {:sent, to, "#{name(to)} has your message."}
    else
      nil -> {:refused, to, "This thread is gone. Close the window and open it again."}
      {:error, words} -> {:refused, to, words}
    end
  end

  # The same message id, so a machine that took it and answered late does not get it twice.
  defp keep(%{"instance" => instance} = to, place, mid, text) do
    Kept.keep(place, mid, text)
    {:sent, to, "#{name(to)} gets your message when #{instance} answers again."}
  end

  defp start(instance, %{"project" => project, "domain" => domain})
       when is_binary(instance) and is_binary(project) and domain in ["work", "personal"] do
    choice = %{project: project, domain: String.to_existing_atom(domain)}

    case Remote.create_thread(instance, :all, choice) do
      {:ok, path} -> {:ok, Path.basename(path)}
      {:error, {:refused, words}} -> {:error, words}
      {:error, _why} -> {:error, Reach.why(instance, "#{instance} did not answer.")}
    end
  end

  defp start(nil, %{"project" => slug}) when is_binary(slug) do
    with %{} = project <- Projects.get_by_slug(slug, as: :owner),
         {:ok, thread} <- Threads.create(project, %{}, by: :owner) do
      {:ok, thread.id}
    else
      nil -> {:error, "The project #{slug} is gone."}
      {:error, why} -> {:error, Ontic.Reason.words(why, "Starting a thread")}
    end
  end

  defp start(_instance, _subject),
    do: {:error, "No agent owns this, and it is in no project where a new thread could start."}

  defp name(to), do: to["name"] || "The agent"

  defp path(%{"instance" => instance, "slug" => slug}) when is_binary(instance),
    do: Remote.thread_path(instance, slug)

  defp path(%{"slug" => slug}), do: "/chat/" <> slug

  @impl Phoenix.LiveComponent
  def render(%{subject: nil} = assigns) do
    ~H"""
    <div id={@id} class="contents"></div>
    """
  end

  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        id={@id <> "-sheet"}
        desk={:popover}
        width={:panel}
        anchor={~s([id="#{@beside}"])}
        follow
        trigger={~s([id="#{@from}"])}
        focus={"##{@id}-text"}
        search={false}
        role="dialog"
        aria-labelledby={@id <> "-title"}
        close={JS.push("close", target: @myself)}
      >
        <header class="flex min-w-0 items-start gap-2">
          <div class="grid min-w-0 flex-1 gap-0.5">
            <h2 id={@id <> "-title"} class="truncate text-body-sm font-semibold text-ink">
              {if @to["slug"], do: "Ask " <> (@to["name"] || "the agent"), else: "Ask in a new thread"}
            </h2>
            <p class="truncate text-caption text-graphite">
              About {@subject["about"]}<span :if={@to["instance"]}> on {@to["instance"]}</span>
            </p>
          </div>
          <.icon_button
            id={@id <> "-close"}
            icon="hero-x-mark"
            label="Close"
            size="sm"
            phx-click="close"
            phx-target={@myself}
            class="-mt-1 -mr-1.5"
          />
        </header>
        <%= case @state do %>
          <% {:sent, words, path} -> %>
            <div id={@id <> "-sent"} role="status" class="grid gap-3">
              <p class="text-body-sm text-ink">{words}</p>
              <.button id={@id <> "-view"} navigate={path} size="sm" class="justify-self-start">
                View the response
              </.button>
            </div>
          <% _writing -> %>
            <.form
              for={%{}}
              id={@id <> "-form"}
              phx-submit="send"
              phx-target={@myself}
              phx-hook=".AskForm"
              data-about={@subject["about"]}
              data-beside={@beside}
              class="grid gap-3"
            >
              <div id={@id <> "-field"} phx-update="ignore">
                <.input
                  bare
                  type="textarea"
                  rows="3"
                  class="max-h-32"
                  id={@id <> "-text"}
                  name="text"
                  value=""
                  placeholder={@subject["hint"]}
                  aria-label="Your message"
                  autocomplete="off"
                />
              </div>
              <p :if={@form_error} id={@id <> "-error"} role="alert" class="text-meta text-stuck-ink">
                {@form_error}
              </p>
              <div class="flex items-center justify-between gap-3">
                <p class="text-caption text-graphite">Its link and state go along.</p>
                <.button
                  id={@id <> "-send"}
                  type="submit"
                  intent={:primary}
                  size="sm"
                  disabled={@state == :sending}
                >
                  {if @state == :sending, do: "Sending", else: "Send"}
                </.button>
              </div>
            </.form>
        <% end %>
      </.sheet>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".AskForm">
        import {dropDraft, readDraft, typeDraft} from "@/js/stored_drafts.js"

        export default {
          mounted() {
            this.key = "ontic:draft:ask:" + this.el.dataset.about
            this.input = this.el.querySelector("textarea")
            this.input.value = readDraft(this.key)?.text || ""
            this.input.addEventListener("input", () => {
              if (this.input.value) typeDraft(this.key, {text: this.input.value})
              else dropDraft(this.key)
            })
            // As in the composer: Enter sends, Shift Enter adds a line, and so does a phone's Return.
            this.input.addEventListener("keydown", e => {
              if (e.isComposing || e.keyCode === 229 || e.key !== "Enter" || e.altKey) return
              const phoneKeys = document.documentElement.hasAttribute("data-phone-keys")
              if (!e.metaKey && !e.ctrlKey && (e.shiftKey || phoneKeys)) return
              e.preventDefault()
              const button = this.el.querySelector("button[type=submit]")
              if (!button.disabled) this.el.requestSubmit(button)
            })
            this.handleEvent("ask:sent", ({about}) => dropDraft("ontic:draft:ask:" + about))
            requestAnimationFrame(() => this.showRow())
          },
          // The phone's sheet comes up from the bottom, and the row it is about stays above it,
          // the last one of a page too.
          showRow() {
            const row = document.getElementById(this.el.dataset.beside), sheet = this.el.closest(".o-sheet")
            this.main = document.getElementById("main")
            if (!row || !sheet || !this.main || getComputedStyle(sheet).position !== "fixed") return
            const under = row.getBoundingClientRect().bottom - (innerHeight - sheet.offsetHeight) + 8
            if (under <= 0) return
            this.main.style.paddingBottom = sheet.offsetHeight + "px"
            this.main.scrollBy({top: under})
          },
          destroyed() { if (this.main) this.main.style.paddingBottom = "" },
        }
      </script>
    </div>
    """
  end
end
