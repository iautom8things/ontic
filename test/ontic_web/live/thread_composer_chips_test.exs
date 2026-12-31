defmodule OnticWeb.ThreadComposerChipsTest do
  # The composer's chips, reply quoting and file attachments on the fake harness.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [await_event: 2, eventually: 2]
  import Ontic.TestTmp, only: [file!: 1]

  alias Ontic.{FakeHarness, Repo, Runtime}
  alias Ontic.Composer.Chip
  alias Ontic.Runtime.Inbox.Row
  alias OnticWeb.Components.Controls
  alias OnticWeb.HookSource

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCioAAAAASUVORK5CYII="
       )

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    fake = FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded, log: fake.log}
  end

  @tag spec: ["ontic.web.threads.req.selection_quote", "ontic.web.threads.req.composer_chips"]
  test "quoted selections send as blockquotes, and chip-restore enforces thread scope",
       %{conn: conn, s: s, log: log} do
    id = start!(s.pm)
    view = page(conn, ~p"/chat/triage-pm")

    assert has_element?(
             view,
             "#dock-band[phx-hook$=SelectionQuote][data-quote-author='Triage PM']"
           )

    assert has_element?(view, "#selection-bar[hidden] [data-selection-quote]", "Quote")
    refute has_element?(view, "#composer-chips")

    quote_text(view, "Triage PM", "Ship the poller fix.\nThen watch the queue.")
    assert has_element?(view, "#composer-chips [data-chip=quote]", "Triage PM")
    assert has_element?(view, "#composer-chips [data-chip=quote]", "“Ship the poller fix.”")

    view
    |> element("#composer-chips button[aria-label='Remove the quote from Triage PM']")
    |> render_click()

    refute has_element?(view, "#composer-chips")

    quote_text(view, "Triage PM", "Ship the poller fix.\nThen watch the queue.")
    quote_text(view, "You", "Is the queue drained?", "owner")
    say(view, "Do it today.", "m-quote")
    await_event(id, {:turn_done, _})

    expected =
      "> Ship the poller fix.\n> Then watch the queue.\n\n> Is the queue drained?\n\nDo it today."

    assert Enum.any?(FakeHarness.prompts(log), &String.ends_with?(&1["text"], "\n\n" <> expected))
    refute has_element?(view, "#composer-chips")

    {:ok, file} = Ontic.Attachments.put_file(scope(view), file!("a log line\n"), "app.log")
    reloaded = page(conn, ~p"/chat/triage-pm")

    reloaded
    |> element("#composer")
    |> render_hook("chip-restore", %{
      "chips" => [
        %{"kind" => "quote", "label" => "Triage PM", "body" => "Point 1."},
        %{"kind" => "file", "file" => file.id, "label" => "app.log", "scan" => "clean"},
        %{"kind" => "file", "file" => other_thread_file(), "label" => "theirs.txt"}
      ]
    })

    assert has_element?(reloaded, "#composer-chips [data-chip=quote]", "Point 1.")
    assert has_element?(reloaded, "#composer-chips [data-chip=file]", "app.log")
    refute has_element?(reloaded, "#composer-chips", "theirs.txt")
  end

  # An agent with no project reads both domains on a work login, so its session is not in the
  # login's own.
  @tag spec: ["ontic.web.threads.req.file_attachments"]
  test "the first message to a sleeping chief of staff on a work login takes its file",
       %{conn: conn, s: s} do
    version = Ontic.Agents.current_version(s.chief)
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {version.harness, version.profile}, :work)
    view = page(conn, ~p"/chat/chief-of-staff")
    upload!(view, "app.log", "a log line\n")
    say(view, "Read this.", "m-first-file")

    assert eventually(fn -> Repo.get_by(Row, message_id: "m-first-file") end, 5_000)
    refute has_element?(view, "#composer-image-error")

    assert [%{name: "app.log"}] =
             Row.images(Repo.get_by!(Row, message_id: "m-first-file").attachments)
  end

  @tag spec: ["ontic.web.threads.req.file_attachments", "ontic.web.threads.req.paste_fold"]
  test "files of any type and size attach as chips and reach the harness as paths",
       %{conn: conn, s: s, log: log} do
    id = start!(s.pm)
    view = page(conn, ~p"/chat/triage-pm")
    assert has_element?(view, "#composer[data-files=true]")

    pasted = String.duplicate("line of a long log\n", 2_000)
    upload!(view, "pasted.txt", pasted)
    upload!(view, "Q3 deck.pdf", "%PDF-1.7\n%%EOF\n")

    assert has_element?(view, "#composer-chips [data-chip=file]", "pasted.txt")
    assert has_element?(view, "#composer-chips [data-chip=file]", "38.0 KB")

    assert has_element?(
             view,
             "#composer-chips [data-chip=file] [data-scan=unscanned][title='Not checked for secrets']",
             "Not scanned"
           )

    # Past the 16 MB a message's files could once total.
    upload!(view, "Screen Recording.mov", <<0, "ftypqt  ">> <> :binary.copy(<<0>>, 17_000_000))
    refute has_element?(view, "#composer-image-error")
    assert has_element?(view, "#composer-chips [data-chip=file]", "Screen Recording.mov")
    assert has_element?(view, "#composer-chips [data-chip=file]", "17.0 MB")

    # A reload brings the same chips back.
    saved =
      for chip <- :sys.get_state(view.pid).socket.assigns.chips["triage-pm"],
          do: %{"kind" => "file", "file" => chip.meta.id, "label" => chip.label}

    reloaded = page(conn, ~p"/chat/triage-pm")
    reloaded |> element("#composer") |> render_hook("chip-restore", %{"chips" => saved})
    assert has_element?(reloaded, "#composer-chips [data-chip=file]", "Screen Recording.mov")
    refute has_element?(reloaded, "#composer-image-error")

    # A picture goes as one. An SVG Ontic does not read as a picture is a file.
    upload!(view, "dot.png", @png, :images)
    assert has_element?(view, "[data-draft-image]", "dot.png")
    upload!(view, "logo.svg", "<!-- Generator: Illustrator -->\n<svg></svg>", :images)
    refute has_element?(view, "#composer-image-error")
    assert has_element?(view, "#composer-chips [data-chip=file]", "logo.svg")

    say(view, "", "m-files")
    await_event(id, {:turn_done, _})

    row = Repo.get_by!(Row, session_id: id, message_id: "m-files")
    assert [png, text, pdf, video, svg] = Row.images(row.attachments)
    assert {png.name, svg.name} == {"dot.png", "logo.svg"}

    # An older release draws each ref under "images" by its width.
    assert [%{"mime" => "image/png", "width" => 1, "height" => 1}] = row.attachments["images"]
    assert length(row.attachments["files"]) == 4

    # A row it wrote holds its PDFs there.
    assert [%{mime: "application/pdf"}] =
             Row.images(%{"images" => [Enum.at(row.attachments["files"], 1)]})

    assert {video.name, video.mime} == {"Screen Recording.mov", "video/quicktime"}
    assert File.stat!(video.path).size == 17_000_009

    assert {text.name, text.mime, pdf.name, pdf.mime} ==
             {"pasted.txt", "text/plain", "Q3 deck.pdf", "application/pdf"}

    sent =
      "Attached file (pasted.txt): #{text.path}\n\nAttached file (Q3 deck.pdf): #{pdf.path}" <>
        "\n\nAttached file (Screen Recording.mov): #{video.path}" <>
        "\n\nAttached file (logo.svg): #{svg.path}"

    assert Enum.any?(FakeHarness.prompts(log), &String.ends_with?(&1["text"], "\n\n" <> sent))
    wait_for(view, "#entry-you-m-files [data-file-attachment][download='pasted.txt']")
    wait_for(view, "#entry-you-m-files [data-file-attachment][download='Screen Recording.mov']")

    # After a reload the harness's history has the text, and the row the files.
    stored = %{role: :user, message_id: "m-files", text: sent, at: DateTime.utc_now()}
    FakeHarness.put_env(FakeHarness, history: [stored])
    reloaded = page(conn, ~p"/chat/triage-pm")
    bubble = "#entry-you-s-m-files"
    wait_for(reloaded, bubble <> " [data-file-attachment][download='Screen Recording.mov']")
    assert has_element?(reloaded, bubble <> " img[alt='dot.png']")

    for name <- ["pasted.txt", "Q3 deck.pdf", "logo.svg"] do
      assert has_element?(reloaded, bubble <> " [data-file-attachment][download='#{name}']")
    end
  end

  @tag spec: ["ontic.web.threads.req.file_attachments"]
  test "a file and a picture say how much of them is sent", %{conn: conn, s: s} do
    start!(s.pm)
    view = page(conn, ~p"/chat/triage-pm")
    view |> element("#composer") |> render_hook("allow_files", %{})

    for {kind, name, chip} <- [
          {:files, "app.log", "[data-uploading-file]"},
          {:images, "dot.png", "[data-uploading-image]"}
        ] do
      upload =
        file_input(view, "#composer-image-upload", kind, [
          %{name: name, content: String.duplicate("a", 100), type: "application/octet-stream"}
        ])

      render_upload(upload, name, 40)
      assert has_element?(view, chip, name)
      assert has_element?(view, chip, "40%")
    end
  end

  @tag spec: ["ontic.web.threads.req.file_attachments"]
  test "a file that is attached does not upload again when more are added", %{conn: conn, s: s} do
    start!(s.pm)
    view = page(conn, ~p"/chat/triage-pm")
    view |> element("#composer") |> render_hook("allow_files", %{})

    for {kind, name, chip} <- [
          {:files, "app.log", "[data-uploading-file]"},
          {:images, "dot.txt", "[data-uploading-image]"}
        ] do
      upload =
        file_input(view, "#composer-image-upload", kind, [
          %{name: name, content: "line\n", type: "text/plain"}
        ])

      render_upload(upload, name)
      wait_for(view, "#composer-chips [data-chip=file]")

      # The browser named it once more before it heard that the file is attached.
      view |> form("#composer-image-upload") |> render_change(upload)
      refute has_element?(view, chip)
    end

    # The same file is a new one when they add it again.
    log = "#composer-chips button[aria-label='Remove app.log']"
    view |> element(log) |> render_click()
    refute has_element?(view, log)
    upload!(view, "app.log", "line\n")
    wait_for(view, log)

    say(view, "Read them", "m-again")
    assert MapSet.size(:sys.get_state(view.pid).socket.assigns.uploaded) == 0
  end

  @tag spec: [
         "ontic.web.threads.req.file_attachments",
         "ontic.web.threads.req.paste_fold",
         "ontic.web.threads.req.selection_quote"
       ]
  test "PDF chips warn on non-Claude harnesses, and hooks fold 32 KiB pastes and quote on tap" do
    chip =
      Chip.file(%{
        id: "work-a-b.pdf",
        name: "Q3 deck.pdf",
        mime: "application/pdf",
        bytes: 2_048,
        scan: :unscanned
      })

    for harness <- [:codex, :antigravity, :grok] do
      assert render_component(&Controls.composer_chips/1, chips: [chip], harness: harness) =~
               "Only Claude reads PDFs."
    end

    refute render_component(&Controls.composer_chips/1, chips: [chip], harness: :claude) =~
             "Only Claude"

    composer = HookSource.read!("lib/ontic_web/components/thread_components.ex", ".Composer")
    assert composer =~ "const FOLD_BYTES = 32768"
    assert composer =~ ~s|this.addImages([new File([text], "pasted.txt"|

    quote = HookSource.read!("lib/ontic_web/components/thread_components.ex", ".SelectionQuote")
    assert quote =~ ~s|window.addEventListener("ontic:quote"|
    assert quote =~ ~s|this.pushEvent("chip-add", {kind: "quote"|
    refute quote =~ "keydown"
  end

  ## Helpers

  defp start!(agent) do
    {:ok, id} = Runtime.start_session(agent, kind: :chat)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    id
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    wait(fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end)
    view
  end

  defp say(view, text, mid),
    do:
      view |> element("#composer") |> render_hook("send", %{"text" => text, "message_id" => mid})

  defp quote_text(view, label, body, by \\ "agent") do
    view
    |> element("#dock-band")
    |> render_hook("chip-add", %{"kind" => "quote", "label" => label, "by" => by, "body" => body})
  end

  defp upload!(view, name, content, kind \\ :files) do
    view |> element("#composer") |> render_hook("allow_files", %{})

    upload =
      file_input(view, "#composer-image-upload", kind, [
        %{name: name, content: content, type: "application/octet-stream", last_modified: 1}
      ])

    render_upload(upload, name)
  end

  defp scope(view) do
    %{session_id: session_id} = :sys.get_state(view.pid).socket.assigns
    Ontic.Attachments.scope(Repo.get!(Ontic.Sessions.Session, session_id))
  end

  defp other_thread_file do
    {:ok, ref} =
      Ontic.Attachments.put_file({:work, Ecto.UUID.generate()}, file!("theirs\n"), "theirs.txt")

    ref.id
  end

  defp wait(fun), do: assert(eventually(fun, 5_000))
  defp wait_for(view, selector), do: wait(fn -> has_element?(view, selector) end)
end
