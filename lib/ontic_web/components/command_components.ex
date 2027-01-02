defmodule OnticWeb.Components.CommandComponents do
  @moduledoc """
  The pieces that show a command routine and its runs on Schedules, on the
  routine's page, in Test, on Home and in the approval cards
  (ontic.command_routines.req.page and req.approval). Every time reads through
  `Ontic.Stamp`, and nothing here reads the database or the disk.

  What a program printed stands in mono, so it never reads as Ontic's own words.
  """
  use OnticWeb, :html

  import OnticWeb.Components.HoldWords, only: [agent_words: 1]
  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.{Activity, Diagnose, Stamp}
  alias Ontic.CommandRoutines.{Exec, Limits, Routine, Run}
  alias OnticWeb.Components.ScheduleComponents
  alias OnticWeb.ThreadComponents

  # A longer line is cut on the page, or one line of a megabyte would hold up
  # every redraw. The file keeps it whole.
  @line_characters 2_000
  @silent_ms 30 * 60_000

  ## A run in words

  @doc """
  A run's state in one line of words, such as "Finished at 04:29 after 2 h 59 min.
  Nothing to report". No run reads "Not run yet".

  `short` leaves out what the run said and printed last, for a page that shows its
  result and its log right under the line.
  """
  attr :run, :any, required: true, doc: "the `Ontic.CommandRoutines.Run`, or nil"
  attr :now, DateTime, required: true
  attr :line, :string, default: nil, doc: "the log's last line, live while it runs"
  attr :updating?, :boolean, default: false, doc: "Ontic waits for an update, so nothing starts"
  attr :short, :boolean, default: false
  attr :id, :string, default: nil, doc: "for a page that shows the same run twice"
  attr :class, :any, default: nil

  def state_line(assigns) do
    assigns =
      assign(assigns,
        id: assigns.id || "run-state-" <> if(assigns.run, do: assigns.run.id, else: "none"),
        words: words(assigns.run, assigns)
      )

    ~H"""
    <span id={@id} class={["wrap-anywhere text-ink", @class]} phx-no-format><.lamp
        data-ink-fact
        kind={@words.lamp}
        variant={:text}
        size="body"
        class="align-bottom"
      >{@words.head}<ThreadComponents.clock
          :if={@words[:since]}
          id={@id <> "-clock"}
          since={@words.since}
          long
        /></.lamp>{@words[:text]}<span
        :if={@words[:output]}
        class="font-mono text-code text-ink-2"
      >{@words.output}</span></span>
    """
  end

  # The coloured head of the line, Ontic's own words after it, then what the
  # program printed.
  defp words(nil, _opts), do: %{lamp: "quiet", head: "Not run yet"}

  defp words(%Run{} = run, opts),
    do: run |> Run.state() |> words(run, opts) |> Map.put(:lamp, lamp_kind(Run.state(run)))

  defp words(:starting, _run, %{updating?: true}), do: %{head: "Starts after the update"}
  defp words(:starting, _run, _opts), do: %{head: "Starting"}

  defp words(:running, run, opts),
    do: with_output(%{head: "Running for ", since: run.started_at}, " · ", opts.line, opts)

  defp words(:stopping, _run, _opts),
    do: %{
      head: "Stopping.",
      text: " It gets #{Limits.stop_grace_seconds()} seconds to clean up"
    }

  defp words(:waiting, run, opts) do
    code = if run.exit_code, do: " with exit code #{run.exit_code}"

    %{
      head: "Try #{run.attempt - 1} failed#{code}.",
      text: " Next try #{Stamp.at(run.retry_at, opts.now)}"
    }
  end

  defp words(:ok, run, opts) do
    said = if opts.short, do: "", else: headline(run.result) || "Nothing to report"
    ended("Finished", run, said, opts)
  end

  defp words(:failed, run, opts),
    do: with_output(ended("Failed", run, why(run), opts), ": ", opts.line || run.last_line, opts)

  defp words(:timed_out, run, _opts),
    do: %{head: "Stopped at its limit of " <> limit_words(run.time_limit_minutes)}

  defp words(:stopped, run, opts),
    do: %{head: "#{stopped_by(run)} #{Stamp.at(run.finished_at, opts.now)}"}

  defp words(:interrupted, run, opts),
    do: with_reason("Interrupted " <> Stamp.at(run.finished_at, opts.now), run.reason)

  defp words(:missed, run, _opts), do: with_reason("Skipped", run.reason)

  defp words(:ended, run, opts), do: %{head: "Ended " <> Stamp.at(run.finished_at, opts.now)}

  defp with_reason(head, nil), do: %{head: head}
  defp with_reason(head, reason), do: %{head: head <> ".", text: " " <> bare(reason)}

  defp with_output(words, _between, _line, %{short: true}), do: words

  defp with_output(words, between, line, _opts) when is_binary(line) and line != "",
    do: Map.merge(words, %{text: (words[:text] || "") <> between, output: line})

  defp with_output(words, _between, _line, _opts), do: words

  @doc "The lamp of a run's state: live while it goes on, stuck when it broke."
  @spec lamp_kind(Run.state()) :: String.t()
  def lamp_kind(state) when state in [:starting, :running, :stopping], do: "live"
  def lamp_kind(:ok), do: "done"
  def lamp_kind(state) when state in [:failed, :timed_out], do: "stuck"
  def lamp_kind(_state), do: "quiet"

  # "Failed at 05:20" in the lamp, then " after 33 min. " and the rest. The lamp takes
  # the full stop of a run that never started, since no space may stand before it.
  defp ended(word, run, rest, opts) do
    head = "#{word} #{Stamp.at(run.finished_at, opts.now)}"

    case {took(run), rest} do
      {"", ""} -> %{head: head}
      {"", rest} -> %{head: head <> ".", text: " " <> rest}
      {took, ""} -> %{head: head, text: took}
      {took, rest} -> %{head: head, text: "#{took}. #{rest}"}
    end
  end

  # " after 33 min", or nothing for a run that never started.
  defp took(%Run{started_at: %DateTime{} = from, finished_at: %DateTime{} = to}),
    do: " after " <> Activity.duration(DateTime.diff(to, from, :millisecond))

  defp took(%Run{}), do: ""

  defp why(%Run{reason: reason}) when is_binary(reason), do: bare(reason)

  defp why(%Run{exit_code: code}) when is_integer(code),
    do: code |> exit_words(nil) |> elem(0) |> bare()

  defp why(%Run{}), do: "It gave no reason"

  defp stopped_by(%Run{stopped_by: "owner"}), do: "Stopped by you"

  # The run keeps the slug of the agent that stopped it, and its name in the reason.
  defp stopped_by(%Run{reason: "Stopped by " <> _name = reason}), do: bare(reason)
  defp stopped_by(%Run{stopped_by: slug}) when is_binary(slug), do: "Stopped by " <> slug
  defp stopped_by(%Run{}), do: "Stopped"

  defp bare(sentence), do: String.trim_trailing(sentence, ".")

  @doc "The first line with words of what a run said, without a heading's marks, or nil."
  @spec headline(String.t() | nil) :: String.t() | nil
  def headline(nil), do: nil

  def headline(result) do
    result
    |> String.split("\n")
    |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("#") |> String.trim_leading()))
    |> Enum.find(&(&1 != ""))
  end

  @doc """
  An exit code in words. A missing program (127) also answers the folders of `path`
  it was looked for in, to show one per line; every other code answers none.
  """
  @spec exit_words(integer(), String.t() | nil) :: {String.t(), [Path.t()]}
  def exit_words(126, _path),
    do: {"Its folder or a program could not be used (exit code 126).", []}

  def exit_words(127, path),
    do: {"A program was not found (exit code 127).", String.split(path || "", ":", trim: true)}

  def exit_words(137, _path),
    do: {"Something killed it (exit code 137). The machine may have run out of memory.", []}

  def exit_words(143, _path), do: {"Something ended it from outside (exit code 143).", []}

  def exit_words(code, _path) when code > 128,
    do: {"Ended by signal #{code - 128} (exit code #{code}).", []}

  def exit_words(code, _path), do: {"Exit code #{code}.", []}

  @doc "A time limit in words: \"10 min\", \"4 h\", \"1 h 30 min\"."
  @spec limit_words(pos_integer()) :: String.t()
  def limit_words(minutes) when minutes < 60, do: "#{minutes} min"
  def limit_words(minutes) when rem(minutes, 60) == 0, do: "#{div(minutes, 60)} h"
  def limit_words(minutes), do: "#{div(minutes, 60)} h #{rem(minutes, 60)} min"

  @doc "When a routine runs, on the reader's clock, or \"Only when started\"."
  @spec cadence_words(String.t() | nil) :: String.t()
  def cadence_words(nil), do: Routine.cadence(%Routine{cron: nil})
  def cadence_words(cron), do: ScheduleComponents.schedule_phrase(cron)

  @doc """
  What Diagnose sends about a run that failed, for `<.diagnose>`. The last line went
  through the secret scanner when the run ended.
  """
  @spec run_failure(Run.t()) :: Diagnose.failure()
  def run_failure(%Run{} = run) do
    Diagnose.failure(
      what: "The command routine #{run.name}",
      error: Enum.join([why(run) | List.wrap(run.last_line)], ": "),
      at: run.finished_at,
      records: [{"command routine", run.routine_id}, {"command run", run.id}],
      modules: ["Ontic.CommandRoutines", "Ontic.CommandRoutines.Runner"],
      page: Run.path(run)
    )
  end

  @doc """
  The lines that run a command by hand in a terminal. A script with `#!` is for
  another program, so it comes alone.
  """
  @spec copy_text(%{:folder => String.t(), :script => String.t(), optional(any()) => any()}) ::
          String.t()
  def copy_text(%{script: "#!" <> _rest = script}), do: script

  # A linked machine may tell the name of the folder alone, which leads nowhere.
  def copy_text(%{folder: <<first, _rest::binary>> = folder, script: script})
      when first in ~c"/~",
      do: "cd #{quoted(folder)}\n#{script}"

  def copy_text(%{script: script}), do: script

  # The shell only opens a "~" that stands outside the quotes.
  defp quoted("~"), do: "~"
  defp quoted("~" <> "/" <> rest), do: "~" <> "/" <> quoted(rest)

  defp quoted(path) do
    if path =~ ~r/\A[\w@%+=:,.\/-]+\z/,
      do: path,
      else: "'" <> String.replace(path, "'", "'\\''") <> "'"
  end

  ## The log

  @doc """
  A run's log: mono, wrapped, following its end while the run goes on. When the
  reader scrolls up it keeps the line they read in its place and offers "Jump to
  the end".

  Each line has an id made of its own text, so an update sends and draws the new
  lines alone, and a selection in the others stays.

  `earlier` is the event that asks for more lines. `follow` is an event that says
  whether the reader is at the end (`%{"following" => boolean}`), for a page that stops
  reading the file while they are not.
  """
  attr :id, :string, default: "command-log"
  attr :run, Run, required: true
  attr :tail, :map, required: true, doc: "what `Ontic.CommandRoutines.Log.tail/2` answers"
  attr :path?, :boolean, default: true, doc: "false when the file is on another machine"
  attr :following?, :boolean, default: false
  attr :earlier, :any, default: nil
  attr :follow, :string, default: nil
  attr :now, DateTime, default: nil
  attr :class, :any, default: nil

  def command_log(assigns) do
    assigns =
      assign(assigns,
        lines: lines(assigns.id, assigns.tail.text),
        silent: silent(assigns.run, assigns.tail, assigns.now || DateTime.utc_now()),
        path: Path.join(Exec.dir(assigns.run.id, assigns.run.attempt), "output.log")
      )

    ~H"""
    <section
      id={@id}
      phx-hook=".CommandLog"
      data-following={to_string(@following?)}
      data-follow-event={@follow}
      aria-labelledby={@id <> "-title"}
      class={["grid min-w-0 grid-cols-1 gap-1.5", @class]}
    >
      <header class="-mr-2.5 flex min-w-0 flex-wrap items-center gap-x-1">
        <h3 id={@id <> "-title"} class="mr-auto text-meta font-semibold text-graphite">Log</h3>
        <.button
          :if={@lines != []}
          id={@id <> "-copy"}
          type="button"
          intent={:tertiary}
          size="xs"
          data-copy-from={@id <> "-lines"}
        >
          <.icon name="hero-document-duplicate-micro" class="size-3.5 text-icon" />
          <span data-copy-label>Copy log</span>
        </.button>
        <.button
          :if={@path?}
          id={@id <> "-copy-path"}
          type="button"
          intent={:tertiary}
          size="xs"
          data-copy={@path}
        >
          <span data-copy-label>Copy path</span>
        </.button>
      </header>
      <p :if={@tail.cut?} id={@id <> "-cut"} class="text-meta text-ink-2">
        The middle of this log was left out.
      </p>
      <div class="relative min-w-0">
        <div
          id={@id <> "-box"}
          data-log-box
          role="log"
          aria-live="off"
          aria-label="Log"
          tabindex="0"
          class="max-h-96 min-w-0 overflow-y-auto rounded-lg border border-line bg-well px-3 py-2"
        >
          <.button
            :if={@earlier && @tail.more?}
            id={@id <> "-earlier"}
            type="button"
            intent={:tertiary}
            size="xs"
            phx-click={@earlier}
            class="-ml-2"
          >
            Show earlier lines
          </.button>
          <p :if={@lines == []} id={@id <> "-empty"} class="text-body-sm text-ink-2">
            {if Run.open?(@run), do: "Nothing printed yet.", else: "It printed nothing."}
          </p>
          <div
            id={@id <> "-lines"}
            class="font-mono text-caption text-ink desk:text-meta"
            phx-no-format
          ><span
              :for={{line_id, line} <- @lines}
              :key={line_id}
              id={line_id}
              data-line
              class="block wrap-anywhere whitespace-pre-wrap"
            >{line}</span></div>
        </div>
        <.button
          id={@id <> "-end"}
          type="button"
          size="sm"
          data-log-end
          hidden
          floating
          class="absolute right-3 bottom-3 shadow-pop"
        >
          <.icon name="hero-arrow-down-micro" class="size-4" /> Jump to end
        </.button>
      </div>
      <p :if={@silent} id={@id <> "-silent"} class="text-meta text-ink-2">
        No output for {@silent}.
      </p>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".CommandLog">
        // Within this much of the end the reader still follows it.
        const EDGE = 12

        export default {
          mounted() {
            this.away = false
            this.box = this.el.querySelector("[data-log-box]")
            this.box.addEventListener("scroll", () => this.scrolled(), {passive: true})
            this.el.querySelector("[data-log-end]").addEventListener("click", () => this.toEnd())
            this.toEnd()
          },
          // The line at the top of the box and where it stands. The browser
          // keeps the element, since its id is its text.
          beforeUpdate() {
            this.anchor = null
            if (!this.away) return
            const top = this.box.getBoundingClientRect().top
            for (const line of this.box.querySelectorAll("[data-line]")) {
              const rect = line.getBoundingClientRect()
              if (rect.bottom <= top) continue
              this.anchor = {line, at: rect.top - top}
              break
            }
          },
          updated() {
            if (!this.away) {
              this.toEnd()
            } else if (this.anchor?.line.isConnected) {
              const top = this.box.getBoundingClientRect().top
              this.box.scrollTop += this.anchor.line.getBoundingClientRect().top - top - this.anchor.at
            }
            this.paint()
          },
          toEnd() { this.box.scrollTop = this.box.scrollHeight },
          scrolled() {
            const away = this.box.scrollHeight - this.box.clientHeight - this.box.scrollTop > EDGE
            if (away === this.away) return
            this.away = away
            this.paint()
            const event = this.el.dataset.followEvent
            if (event) this.pushEventTo(this.el, event, {following: !away})
          },
          paint() { this.el.querySelector("[data-log-end]").hidden = !this.away },
        }
      </script>
    </section>
    """
  end

  # Each line under an id made of its text and how often that text stood above it. So
  # when lines leave at the top and arrive at the end, all the others keep their ids,
  # and nothing but the new ones is sent.
  defp lines(_id, ""), do: []

  defp lines(id, text) do
    {lines, _seen} =
      text
      |> String.trim_trailing("\n")
      |> String.split("\n")
      |> Enum.map_reduce(%{}, fn line, seen ->
        hash = :erlang.phash2(line)
        nth = Map.get(seen, hash, 0)
        {{"#{id}-#{hash}-#{nth}", cut(line) <> "\n"}, Map.put(seen, hash, nth + 1)}
      end)

    lines
  end

  defp cut(line) when byte_size(line) <= @line_characters, do: line

  defp cut(line) do
    case String.split_at(line, @line_characters) do
      {line, ""} -> line
      {start, rest} -> "#{start} … #{String.length(rest)} more characters"
    end
  end

  # A fact and no alarm: agent CLIs print nothing for a long time while they work.
  defp silent(run, tail, now) do
    with true <- Run.state(run) == :running,
         %DateTime{} = at <- tail.at || run.started_at,
         ms when ms >= @silent_ms <- DateTime.diff(now, at, :millisecond) do
      Activity.duration(ms)
    else
      _printing -> nil
    end
  end

  ## The strip

  @doc "The path of `run` on its routine's page, which is `base` for one of a linked machine."
  @spec run_path(String.t() | nil, Run.t()) :: String.t()
  def run_path(nil, run), do: Run.path(run)
  def run_path(base, %Run{id: id}), do: base <> "?run=" <> id

  @doc """
  The last runs as small marks, the oldest left. Colour and shape say the state, and
  each is a link to its run with a title such as "Failed on Thu 24 Dec at 05:20 after
  33 min". No runs draw nothing.

  On the phone a mark is too small for a finger, so with `open` the whole strip is one
  button that runs it, such as opening the list of runs.
  """
  attr :id, :string, required: true
  attr :runs, :list, required: true, doc: "newest first, as the context gives them"
  attr :max, :integer, default: 30
  attr :current, :string, default: nil, doc: "the id of the run that is open"
  attr :patch, :boolean, default: false, doc: "the page that draws it shows the runs itself"
  attr :open, :any, default: nil

  attr :base, :string,
    default: nil,
    doc: "the page of a linked machine's routine, for `run_path/2`"

  attr :now, DateTime, default: nil
  attr :class, :any, default: nil

  def run_strip(assigns) do
    now = assigns.now || DateTime.utc_now()

    marks =
      for run <- assigns.runs |> Enum.take(assigns.max) |> Enum.reverse(),
          do: %{
            id: run.id,
            path: run_path(assigns.base, run),
            state: Run.state(run),
            title: run_title(run, now)
          }

    assigns = assign(assigns, marks: marks, count: length(assigns.runs))

    ~H"""
    <div :if={@marks != []} id={@id} class={@class}>
      <ol aria-label="Last runs" class={["flex h-7 items-end", @open && "max-desk:hidden"]}>
        <li :for={mark <- @marks} class="flex">
          <.link
            {if(@patch, do: [patch: mark.path], else: [navigate: mark.path])}
            id={@id <> "-" <> mark.id}
            data-state={mark.state}
            title={mark.title}
            aria-label={mark.title}
            aria-current={@current == mark.id && "true"}
            class="relative flex h-7 w-2.5 items-end justify-center pb-1.5 hover:bg-hover current:after:absolute current:after:inset-x-0.5 current:after:bottom-0 current:after:h-0.5 current:after:bg-ink"
          >
            <.run_mark state={mark.state} />
          </.link>
        </li>
      </ol>
      <button
        :if={@open}
        id={@id <> "-open"}
        type="button"
        phx-click={@open}
        aria-haspopup="dialog"
        aria-expanded="false"
        data-control
        class="flex min-h-(--o-hit) w-full min-w-0 cursor-pointer items-center gap-2 rounded-md border border-edge bg-raised px-3 text-meta font-semibold text-ink desk:hidden"
      >
        <span class="shrink-0">{@count} {if @count == 1, do: "run", else: "runs"}</span>
        <span
          aria-hidden="true"
          class="flex h-5 min-w-0 flex-1 items-end justify-end gap-0.5 overflow-hidden"
        >
          <.run_mark :for={mark <- @marks} state={mark.state} />
        </span>
        <.icon name="hero-chevron-up-down-mini" class="size-4 shrink-0 text-icon" />
      </button>
    </div>
    """
  end

  attr :state, :atom, required: true

  # Tall is broken, short is fine. Hollow was ended by somebody or by its limit, two
  # halves were cut off in the middle, a dash never ran and a dot runs now.
  defp run_mark(assigns) do
    ~H"""
    <i aria-hidden="true" class={["block w-1.5 shrink-0", mark_shape(@state)]}></i>
    """
  end

  defp mark_shape(:ok), do: "h-2.5 rounded-2xs bg-live"
  defp mark_shape(:failed), do: "h-5 rounded-2xs bg-stuck"
  defp mark_shape(:timed_out), do: "h-5 rounded-2xs border-[1.5px] border-stuck"
  defp mark_shape(:stopped), do: "h-2.5 rounded-2xs border-[1.5px] border-mark"
  defp mark_shape(:interrupted), do: "h-2.5 border-y-[3px] border-mark"
  defp mark_shape(:missed), do: "h-0.5 bg-mark"
  defp mark_shape(:ended), do: "h-2.5 rounded-2xs bg-mark"
  defp mark_shape(:waiting), do: "h-1.5 rounded-round border-[1.5px] border-mark"
  defp mark_shape(_open), do: "h-1.5 rounded-round bg-live o-live-dot"

  @doc "How a run went, as a mark's title and its name for a screen reader."
  @spec run_title(Run.t(), DateTime.t()) :: String.t()
  def run_title(%Run{} = run, now) do
    at = Stamp.at(run.finished_at, now)

    case Run.state(run) do
      :ok -> "Finished #{at}#{took(run)}"
      :failed -> "Failed #{at}#{took(run)}"
      :timed_out -> "Stopped at its limit of #{limit_words(run.time_limit_minutes)} #{at}"
      :stopped -> "#{stopped_by(run)} #{at}#{took(run)}"
      :interrupted -> "Interrupted #{at}"
      :missed -> "Skipped #{Stamp.at(run.scheduled_for || run.finished_at, now)}"
      :ended -> "Ended #{at}"
      :running -> "Running since #{Stamp.stamp(run.started_at, now)}"
      :waiting -> "Next try #{Stamp.at(run.retry_at, now)}"
      :stopping -> "Stopping"
      :starting -> "Starting"
    end
  end

  ## The approval card

  @doc """
  A command an agent proposes, with its whole script. The four approval cards share
  it: each draws its own head with the routine's name and lamp, and this is the rest.
  """
  attr :id, :string, required: true
  attr :payload, :map, required: true, doc: "the hold's payload, where `runs` is \"command\""
  attr :from, :string, default: nil, doc: "the linked machine of that agent"
  attr :who, :string, required: true, doc: "the name of the agent that proposed it"
  attr :at, DateTime, required: true
  slot :actions, doc: "Dismiss, Approve and Approve and run now"

  def command_proposal(assigns) do
    p = assigns.payload
    script = p["script"] || ""

    assigns =
      assign(assigns,
        script: script,
        lines: script |> String.trim_trailing("\n") |> String.split("\n") |> length(),
        cron: filled(p["cron"]),
        folder: filled(p["folder"]) || "~",
        environment: filled(p["environment"]),
        environment_label: if(assigns.from, do: "Environment, names only", else: "Environment"),
        reason: filled(p["reason"]),
        instruction: p["agent_id"] && filled(p["instruction"])
      )

    ~H"""
    <div id={@id} class="grid min-w-0 grid-cols-1 gap-3">
      <div class="grid gap-1">
        <p id={@id <> "-asked"} class="text-meta text-graphite">
          {@who} proposed this command {Stamp.at(@at)}.
        </p>
        <p id={@id <> "-facts"} class="text-body-sm text-ink-2">
          {Enum.join(
            [
              cadence_words(@cron),
              "Tells " <> (filled(@payload["agent_name"]) || "you on Home"),
              "Stops after " <>
                limit_words(@payload["time_limit_minutes"] || Limits.time_limit_minutes()),
              retry_words(@payload["retries"] || 0, @payload["retry_minutes"])
            ],
            " · "
          )}
        </p>
      </div>
      <.agent_words :if={@reason} id={@id <> "-reason"} text={@reason} from={@from} />
      <div class="grid min-w-0 grid-cols-1 gap-1">
        <p class="flex items-baseline justify-between gap-2 text-meta text-graphite">
          <span class="font-semibold">Command</span>
          <span id={@id <> "-lines"}>{@lines} {if @lines == 1, do: "line", else: "lines"}</span>
        </p>
        <.script_block id={@id <> "-script"} script={@script} />
      </div>
      <dl class="grid gap-x-6 gap-y-2 text-body-sm desk:grid-cols-2">
        <.fact label="Folder"><code class="font-mono text-code wrap-anywhere">{@folder}</code></.fact>
        <.fact :if={@environment} label={@environment_label}>
          <code
            id={@id <> "-environment"}
            class="block font-mono text-code wrap-anywhere whitespace-pre-wrap"
            phx-no-format
          >{@environment}</code>
        </.fact>
      </dl>
      <p
        :if={@instruction}
        id={@id <> "-instruction"}
        class="text-body-sm whitespace-pre-wrap wrap-anywhere text-ink"
        phx-no-format
      ><span class="text-graphite">They will be asked to:</span> {@instruction}</p>
      <p
        :if={@payload["unscreened"]}
        id={@id <> "-unscreened"}
        class="flex items-start gap-1.5 rounded-md bg-stuck-wash px-3 py-2 text-meta font-medium text-stuck-ink"
      >
        <.icon name="hero-shield-exclamation-micro" class="mt-0.5 size-3.5 shrink-0" />
        <span class="min-w-0 flex-1 wrap-anywhere">Not screened for secrets.</span>
      </p>
      <p id={@id <> "-rule"} class="text-meta text-ink-2">
        Runs as you, with your logins. {after_words(@cron)}
      </p>
      <div
        :if={@actions != []}
        id={@id <> "-controls"}
        class="grid grid-cols-1 gap-2 desk:flex desk:flex-wrap desk:justify-end"
      >
        {render_slot(@actions)}
      </div>
    </div>
    """
  end

  @doc "A whole script in a mono block that scrolls."
  attr :id, :string, required: true
  attr :script, :string, required: true

  def script_block(assigns) do
    ~H"""
    <pre
      id={@id}
      tabindex="0"
      class="max-h-72 min-w-0 overflow-y-auto rounded-lg border border-line bg-well px-3 py-2 font-mono text-caption wrap-anywhere whitespace-pre-wrap text-ink desk:text-meta"
      phx-no-format
    >{@script}</pre>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div class="grid min-w-0 content-start gap-0.5">
      <dt class="text-meta font-semibold text-graphite">{@label}</dt>
      <dd class="min-w-0 text-ink">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  defp retry_words(0, _wait), do: "No retries"
  defp retry_words(1, wait), do: "Tries once more after #{wait || Limits.retry_minutes()} min"

  defp retry_words(times, wait),
    do: "Tries #{times} more times, #{wait || Limits.retry_minutes()} min apart"

  defp after_words(nil), do: "After this your agents can start it without asking again."

  defp after_words(_cron),
    do: "After this it runs on its schedule, and your agents can start it, without asking again."

  defp filled(text) when is_binary(text), do: if(String.trim(text) != "", do: text)
  defp filled(_missing), do: nil
end
