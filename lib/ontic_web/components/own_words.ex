defmodule OnticWeb.Components.OwnWords do
  @moduledoc """
  The field on every card that waits for the owner, where they write in their own words
  (ontic.attention.own_words).

  It stands in the card, open and one line high. What is in it goes along with whichever button
  they press: the hook puts it on the button as `note`, or into the card's form under that name,
  so each page takes it with the event it handles anyway. A button of the card with
  `data-send-words`, Send as my answer, shows once there are words (app.css), and Cmd+Enter
  presses it.

  With `after?` it takes a note to an answer that can still be taken back, and saves it as they
  type (`Ontic.Holds.add_words/4`).

  The words live in the browser until they went (assets/js/stored_drafts.js), one draft for each
  card. Pictures and files pasted or dropped there go to `OnticWeb.AnswerFileController` at
  once, and a tap waits for one that is still on its way.

  The element with `data-own-words` around the field and its buttons is the card's last band. A
  question about the card (`OnticWeb.Components.CardChat`) stands outside of it. Only a draft has
  this one field for both.
  """
  use Phoenix.Component

  import OnticWeb.Components.Controls, only: [icon_button: 1]
  import OnticWeb.CoreComponents, only: [input: 1]

  alias Ontic.Holds.{Hold, Words}

  attr :id, :string, required: true, doc: "the card's id"
  attr :hold, Hold, required: true
  attr :remote, :string, default: nil, doc: "the row id of a peer's hold"
  attr :thread, :map, default: nil, doc: "the thread of a peer's hold, which keeps its files"
  attr :after?, :boolean, default: false, doc: "a note to the answer they gave"

  attr :note_only?, :boolean,
    default: false,
    doc: "words go with a yes or a no here, and are no answer by themselves"

  attr :placeholder, :string,
    default: nil,
    doc: "on a draft, where the same words can be a question (CardChat.ask_buttons/1)"

  def own_words(assigns) do
    ~H"""
    <div
      id={@id <> "-words"}
      phx-hook=".OwnWords"
      data-draft={"ontic:draft:answer:#{@remote || @hold.id}#{if @after?, do: ":after"}"}
      data-kept={kept(@hold, @after?)}
      data-files={files(@remote, @hold, @thread)}
      data-after={@after?}
      data-hold={!@remote && @hold.id}
      data-row={@remote}
      class="o-own-words grid min-w-0 gap-2"
    >
      <div id={@id <> "-words-field"} phx-update="ignore" class="grid min-w-0 gap-2">
        <.input
          bare
          type="textarea"
          rows="1"
          class="max-h-32"
          id={@id <> "-own"}
          name="words"
          value=""
          placeholder={
            cond do
              @placeholder -> @placeholder
              @after? or @note_only? -> "Add a note"
              true -> "Add a note, or your own answer"
            end
          }
          aria-label={
            cond do
              @placeholder -> @placeholder
              @after? -> "Add a note to your answer"
              @note_only? -> "Add a note, which goes with the button you press"
              true -> "Your own words"
            end
          }
          autocomplete="off"
        />
        <input type="hidden" name="note" value="" data-note />
        <ul data-files-list aria-label="Attached" class="flex flex-wrap gap-2 empty:hidden"></ul>
        <template data-chip>
          <li class="flex min-w-0 max-w-full items-center gap-1 rounded-md border border-line bg-well pl-2 text-meta text-ink aria-busy:opacity-60">
            <span class="min-w-0 truncate"></span>
            <.icon_button icon="hero-x-mark-mini" label="Remove" size="xs" data-remove />
          </li>
        </template>
        <p data-problem role="alert" class="text-meta text-ink empty:hidden"></p>
      </div>
      <p :if={@hold.resting} id={@id <> "-rests"} class="text-meta text-ink-2">
        This Chief of staff rests. It reads your answer when you bring it back.
      </p>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".OwnWords">
        import {dropDraft, readDraft, typeDraft} from "@/js/stored_drafts.js"

        const ATTACHED = /^Attached: (.+) \(\S+\)$/
        // The taps that answer the card. Snooze and the head's other buttons are none.
        const ANSWERS = /answer_|deny|dismiss|allow_|approve|att_decide|att_remote|att_signoff|raise_limit/
        const SAVE_AFTER = 700

        export default {
          mounted() {
            const {draft, kept} = this.el.dataset
            this.field = this.el.querySelector("textarea")
            this.list = this.el.querySelector("[data-files-list]")
            this.uploads = new Set()
            const lines = (kept || "").split("\n")
            this.fill(readDraft(draft) || {
              text: lines.filter(line => !ATTACHED.test(line)).join("\n").trim(),
              files: lines.filter(line => ATTACHED.test(line)),
            })

            this.off = new AbortController()
            // The same question can stand on its card and under what it is about.
            window.addEventListener("ontic:own-words", ({detail}) => {
              if (detail.from !== this.el && detail.draft === this.el.dataset.draft) this.fill(detail.value)
            }, {signal: this.off.signal})
            // On the document, since a redraw can put the field into another card element.
            const on = (type, run) => document.addEventListener(type, e => {
              if (this.card().contains(e.target)) run(e)
            }, {capture: true, signal: this.off.signal})
            this.field.addEventListener("input", () => this.changed())
            this.field.addEventListener("focus", () => this.inReach())
            // The keyboard came, or its row of suggestions.
            window.addEventListener("ontic:viewport", () => {
              const {height} = window.visualViewport
              if (this.room !== height && document.activeElement === this.field) this.inReach()
              this.room = height
            }, {signal: this.off.signal})
            // Where they scroll to by themselves, they stay.
            document.addEventListener("touchmove", () => this.stay(), {passive: true, signal: this.off.signal})
            this.field.addEventListener("keydown", e => {
              if (e.isComposing || e.key !== "Enter" || !(e.metaKey || e.ctrlKey)) return
              e.preventDefault()
              if ("after" in this.el.dataset) return this.keep(true)
              const button = this.card().querySelector("[data-send-words]") || this.el.closest("form")?.querySelector("[type=submit]")
              if (this.note && button && !button.disabled) button.click()
            })
            on("click", e => this.tapped(e))
            on("submit", e => this.tapped(e))
            on("paste", e => {
              const files = [...(e.clipboardData?.files || [])]
              // What a table copies is its text, with a picture of it beside.
              if (!files.length || e.clipboardData.getData("text/plain")) return
              e.preventDefault()
              this.attach(files)
            })
            on("dragover", e => {
              if (!e.dataTransfer.types.includes("Files")) return
              e.preventDefault()
              e.stopPropagation()
              e.dataTransfer.dropEffect = "copy"
            })
            on("drop", e => {
              if (!e.dataTransfer.files.length) return
              e.preventDefault()
              e.stopPropagation()
              this.attach([...e.dataTransfer.files])
            })
          },
          card() { return this.el.closest("[data-own-words]") || this.el },
          // The words go with the tap. One that comes while a file is on its way waits for it.
          tapped(e) {
            const button = e.type === "submit" ? e.submitter : e.target.closest("[phx-click]")
            if (!button || (e.type === "click" && !ANSWERS.test(button.getAttribute("phx-click")))) return
            if (this.uploads.size) {
              e.preventDefault()
              e.stopImmediatePropagation()
              Promise.allSettled([...this.uploads]).then(() => button.click())
              return
            }
            if (e.type === "click") {
              if (this.note) button.setAttribute("phx-value-note", this.note)
              else button.removeAttribute("phx-value-note")
            }
            this.sent = true
          },
          fill({text, files}) {
            this.field.value = text
            this.list.replaceChildren()
            for (const line of files || []) this.chip(line.match(ATTACHED)[1]).dataset.line = line
            this.compose()
          },
          compose() {
            const lines = [...this.list.children].map(chip => chip.dataset.line).filter(Boolean)
            this.note = [this.field.value.trim(), lines.join("\n")].filter(Boolean).join("\n\n")
            this.el.querySelector("[data-note]").value = this.note
            return {text: this.field.value, files: lines}
          },
          changed() {
            this.sent = false
            const value = this.compose()
            if (this.note) typeDraft(this.el.dataset.draft, value)
            else dropDraft(this.el.dataset.draft)
            window.dispatchEvent(new CustomEvent("ontic:own-words", {detail: {from: this.el, draft: this.el.dataset.draft, value}}))
            // A new line, a file or the button that came moved the others down.
            const height = this.card().offsetHeight
            if (this.height !== height) this.inReach()
            this.height = height
            // The first key holds the answer back, and each save after it as long as they write.
            if (!("after" in this.el.dataset) || this.save) return
            const rest = SAVE_AFTER - (Date.now() - (this.kept || 0))
            if (rest <= 0) this.keep()
            else this.save = setTimeout(() => this.keep(), rest)
          },
          // Done with Cmd+Enter: only the seconds of Undo are left then.
          keep(done = false) {
            const {hold, row} = this.el.dataset
            clearTimeout(this.save)
            this.save = null
            this.kept = Date.now()
            this.pushEvent("shell_answer_words", {...(row ? {row} : {id: hold}), note: this.note, done})
            this.sent = true
          },
          problem(words) { this.el.querySelector("[data-problem]").textContent = words || "" },
          chip(name) {
            const chip = this.el.querySelector("[data-chip]").content.firstElementChild.cloneNode(true)
            const remove = chip.querySelector("[data-remove]")
            chip.querySelector("span").textContent = name
            remove.setAttribute("aria-label", "Remove " + name)
            remove.addEventListener("click", () => { chip.remove(); this.told() })
            this.list.append(chip)
            return chip
          },
          // The form around it reads the field again too.
          told() { this.field.dispatchEvent(new Event("input", {bubbles: true})) },
          attach(files) {
            const url = this.el.dataset.files
            if (!url) return this.problem("This card takes no files. Write to the thread instead.")
            this.problem()
            for (const file of files) {
              const chip = this.chip(file.name || "picture.png")
              chip.setAttribute("aria-busy", "true")
              const upload = this.upload(url, file, chip).finally(() => this.uploads.delete(upload))
              this.uploads.add(upload)
            }
          },
          async upload(url, file, chip) {
            const headers = {
              "content-type": "application/octet-stream",
              "x-csrf-token": document.querySelector("meta[name=csrf-token]").content,
            }
            try {
              const name = encodeURIComponent(file.name || "picture.png")
              const answer = await fetch(url + "?name=" + name, {method: "POST", headers, body: file})
              const {line, error} = await answer.json()
              if (!line) throw new Error(error)
              chip.dataset.line = line
              chip.removeAttribute("aria-busy")
            } catch (e) {
              chip.remove()
              this.problem((e instanceof TypeError || !e.message ? "The file did not arrive. Try again." : e.message))
            }
            this.told()
          },
          // The phone's keyboard takes half the screen: the field and the button right under it
          // stay above it, the field first. All the buttons can be higher than what is left.
          inReach() {
            const show = () => {
              if (!document.documentElement.hasAttribute("data-keyboard-open")) return
              const top = el => el.getBoundingClientRect().top
              const [next] = [...this.card().querySelectorAll("[id$=-controls] button")]
                .filter(el => el.getClientRects().length).sort((a, b) => top(a) - top(b))
              next?.scrollIntoView({block: "nearest"})
              this.field.scrollIntoView({block: "nearest"})
            }
            this.stay()
            this.shows = [150, 400, 700].map(ms => setTimeout(show, ms))
          },
          stay() { this.shows?.forEach(clearTimeout) },
          destroyed() {
            this.off.abort()
            this.stay()
            if (this.save) this.keep()
            // Gone after a tap, so it went. Without a connection the draft is all there is.
            if (this.sent && window.liveSocket?.isConnected()) dropDraft(this.el.dataset.draft)
          },
        }
      </script>
    </div>
    """
  end

  defp kept(%Hold{answer: answer}, false), do: Words.typed(answer)
  defp kept(%Hold{answer: answer}, true), do: answer && answer["note"]

  defp files(nil, %Hold{session_id: "" <> _, id: id}, _thread), do: "/holds/#{id}/files"
  defp files("" <> _, _hold, %{files: url}), do: url
  defp files(_remote, _hold, _thread), do: nil
end
