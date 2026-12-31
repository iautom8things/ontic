defmodule Ontic.Messages.FilesTest do
  # Files that go with a message (ontic.tools.message_files). This machine is homebox, the
  # other annex, which answers through Req.Test. The Triage PM runs work, the chief personal.
  use Ontic.RuntimeCase, async: true

  @moduletag :tools

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Attachments, FakeHarness, FleetStub, Instances, Messages, Repo, ToolsHelpers}
  alias Ontic.Fleet.{Outbox, RemoteNotify}
  alias Ontic.Messages.Files
  alias Ontic.Tools.Context

  @log "poller: 3 retries\n"

  setup do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    link!(%{"annex" => ["work", "personal"]})
    dir = Path.join(System.tmp_dir!(), "files-" <> Ecto.UUID.generate())
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # Stands in for secret-scan.
  @behaviour Ontic.Secrets
  @impl Ontic.Secrets
  def screen(text, _opts) do
    case :binary.match(text, "PLANTED-FINDING-0001") do
      :nomatch -> :clean
      {at, length} -> {:found, [%{kind: "api_key", start: at, length: length}]}
    end
  end

  defp link!(machines) do
    entries =
      for {name, domains} <- machines,
          do: %{"name" => name, "ssh_target" => "me@" <> name, "allowed_domains" => domains}

    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!(entries))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp peer(name) do
    {:ok, peer} = Ontic.Fleet.AgentRpc.peer(name)
    peer
  end

  defp file!(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    path
  end

  defp caller(agent), do: agent |> ToolsHelpers.session!() |> Context.for_session()

  defp send!(caller, to, paths) do
    {:ok, answer} = Messages.send(caller, to, "Look at this.", "messages.send", paths)
    answer
  end

  defp row(caller),
    do: Repo.one!(from o in Outbox, where: o.sender_session_id == ^caller.session.id)

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  # What the harness read.
  defp prompt!(log, words) do
    find = fn ->
      log |> FakeHarness.prompts() |> Enum.map(&texts/1) |> Enum.find(&(&1 =~ words))
    end

    eventually(find)
    find.()
  end

  defp texts(prompt), do: prompt |> Jason.encode!() |> String.replace("\\n", "\n")

  defp paths_in(text), do: ~r/^- (\S+) \(/m |> Regex.scan(text) |> Enum.map(&List.last/1)

  # The other machine: what it does with a request of this one's.
  defp serve(answer) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 8_000_000)
      body = if body != "", do: Jason.decode!(body)
      send(test, {:asked, conn.request_path, body})
      answer.(conn, body)
    end)
  end

  @tag spec: "ontic.tools.message_files"
  test "an agent here reads a copy, without the secret, and hears where it lies", %{
    seeded: s,
    log: log,
    dir: dir
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    Ontic.TestEnv.put(Ontic.Secrets, impl: __MODULE__)
    key = "PLANTED-FINDING-0001"
    path = file!(dir, "poller.log", @log <> "key #{key}\n")
    assert %{files: note} = send!(caller(s.chief), id, []) |> Map.put_new(:files, nil)
    assert note == nil

    pm = caller(s.pm)
    assert %{files: note} = send!(pm, id, [path])

    assert note =~
             "With poller.log (1 KB). Ontic took what looks like a secret out of poller.log."

    prompt = prompt!(log, "Files that came with this message")

    assert prompt =~ "poller.log, 1 KB"
    assert [%{"id" => stored}] = pm |> Files.keep([path]) |> elem(1)
    {:ok, copy, _mime} = Attachments.locate(stored, false)
    assert prompt =~ copy
    refute File.read!(copy) =~ key
    assert File.read!(path) =~ key
  end

  @tag spec: "ontic.tools.message_files"
  test "what must not go is refused in words, and then nothing is sent", %{seeded: s, dir: dir} do
    pm = caller(s.pm)
    big = file!(dir, "big.bin", "")
    {:ok, device} = :file.open(big, [:read, :write, :raw])
    {:ok, _} = :file.position(device, 32_000_001)
    :ok = :file.truncate(device)
    :file.close(device)
    secret = file!(dir, ".env", "A=1")
    link = Path.join(dir, "harmless.log")
    File.ln_s!(secret, link)

    for {path, why} <- [
          {big, "a message takes at most 32.0 MB. Push a branch and send its name."},
          {secret, "can hold secrets"},
          {link, "can hold secrets"},
          {file!(dir, "empty.log", ""), "is empty."},
          {dir, "is not a file."},
          {Path.join(dir, "gone.log"), "Ontic could not read"}
        ] do
      assert {:error, words} = Messages.send(pm, "annex/env-pm", "Hi.", "messages.send", [path])
      assert words =~ why
    end

    assert Repo.aggregate(Outbox, :count) == 0
  end

  @tag spec: "ontic.tools.message_files"
  test "a file of a personal chat reaches no work agent, here or there", %{seeded: s, dir: dir} do
    chief = caller(s.chief)
    log = file!(dir, "a.log", @log)
    work = ToolsHelpers.session!(s.pm)
    refused = "A file from a personal chat does not go to an agent that works in work."
    assert {:error, ^refused <> _} = Messages.send(chief, work.id, "Hi.", "messages.send", [log])

    send!(chief, "annex/env-pm", [log])
    assert %{sender_domain: :personal} = row = row(chief)
    assert :failed = Messages.remote_cross_domain(row, :work, "Env PM", [:work, :personal])
    assert %{status: :failed, last_error: ^refused <> _} = Repo.reload(row)

    link!(%{"annex" => ["work"]})

    assert {:error, "The link to annex is for work only" <> _} =
             Messages.send(chief, "annex/env-pm", "Hi.", "messages.send", [log])

    # Nor does a work agent send the copy on, once it has read where it lies.
    {:ok, copy, _mime} = row.files |> hd() |> Map.fetch!("id") |> Attachments.locate(false)
    pm = Context.for_session(work)

    assert {:error, words} = Messages.send(pm, "annex/env-pm", "Hi.", "messages.send", [copy])
    assert words =~ "is personal"
  end

  @tag spec: "ontic.tools.message_files"
  test "the bytes are pushed in pieces before the message, and later ones go ahead", %{
    seeded: s,
    dir: dir
  } do
    pm = caller(s.pm)
    bytes = :crypto.strong_rand_bytes(1_300_000)
    path = file!(dir, "screen.bin", bytes)
    assert %{files: "With screen.bin (1.3 MB)."} = send!(pm, "annex/env-pm", [path])
    row = row(pm)
    assert row.files_wait
    {:ok, _} = Messages.send(pm, "annex/env-pm", "Short.", "messages.send")
    assert [%{body: "Short."}] = Outbox.due("annex", DateTime.add(DateTime.utc_now(), 1))

    # The first piece came before, and the link broke then.
    wire = hd(Files.wire(row.files))
    file = Map.put(wire, "message_id", row.message_id)
    assert {:ok, 524_288} = Files.take("homebox", file, 0, binary_part(bytes, 0, 524_288))

    serve(fn conn, body ->
      case Files.take("homebox", body, body["offset"], Base.decode64!(body["data"])) do
        {:ok, have} -> Req.Test.json(conn, %{"have" => have})
        {:error, why} -> conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => why})
      end
    end)

    :ok = Files.push(peer("annex"))
    offsets = for _piece <- 1..3, do: assert_received({:asked, _path, body}) && body["offset"]
    assert offsets == [0, 524_288, 1_048_576]
    refute_received {:asked, _path, _body}

    refute Repo.reload(row).files_wait
    assert %{"files" => [^wire]} = Outbox.wire(Repo.reload(row))

    assert {:ok, [%{"id" => id}]} =
             Files.land("homebox", row.message_id, [wire], {:work, pm.session.id})

    {:ok, copy, _mime} = Attachments.locate(id, false)
    assert File.read!(copy) == bytes
  end

  @tag spec: ["ontic.tools.message_files", "ontic.domains.req.one_domain_messages"]
  test "no file leaves when the owner narrows the link while its message waits", %{
    seeded: s,
    dir: dir
  } do
    log = file!(dir, "a.log", @log)
    serve(fn conn, _body -> Req.Test.json(conn, %{"have" => byte_size(@log)}) end)

    ways = [
      fn _row -> Files.push(peer("annex")) end,
      fn _row -> assert Outbox.files_for("annex") == [] end,
      fn row ->
        [%{"sha256" => sha256}] = Files.wire(row.files)

        assert {:error, "No message waits for that file."} =
                 Outbox.file_piece("annex", row.message_id, sha256, 0)
      end
    ]

    for leave <- ways do
      link!(%{"annex" => ["work", "personal"]})
      chief = caller(s.chief)
      send!(chief, "annex/env-pm", [log])
      assert %{status: :queued, files_wait: true} = row = row(chief)
      link!(%{"annex" => ["work"]})
      leave.(row)

      assert %{status: :failed, body: nil, last_error: "The link to annex is for work only" <> _} =
               Repo.reload(row)
    end

    refute_received {:asked, _path, _body}
  end

  @tag spec: ["ontic.tools.message_files", "ontic.domains.req.one_domain_messages"]
  test "a project the owner opened sends text over a link for work, and no file", %{dir: dir} do
    link!(%{"annex" => ["work"]})
    %{project: project, agent: agent} = env_pm!()
    on = %{"linked_messages" => true}
    {:ok, _} = Ontic.Projects.update_autonomy(:owner, project, on)
    log = file!(dir, "a.log", @log)

    for login <- [%{}, %{profile: "work", domain: :work}] do
      sender = agent |> ToolsHelpers.session!(login) |> Context.for_session()

      assert {:error, "The link to annex takes no files from here. Send text only."} =
               Messages.send(sender, "annex/env-pm", "Hi.", "messages.send", [log])

      assert {:ok, _} = Messages.send(sender, "annex/env-pm", "Hi.", "messages.send")
    end
  end

  @tag spec: "ontic.tools.long_messages"
  test "a text over 64 KiB goes to a linked machine as a file, checked for secrets", %{
    seeded: s,
    dir: dir
  } do
    Ontic.TestEnv.put(Ontic.Secrets, impl: __MODULE__)
    pm = caller(s.pm)
    lines = String.duplicate("a line of the report\n", 4_000)
    text = "Read all of this.\n" <> lines <> "key PLANTED-FINDING-0001 end"
    path = file!(dir, "poller.log", @log)

    assert {:ok, %{message: told, files: "With poller.log (1 KB)."}} =
             Messages.send(pm, "annex/env-pm", text, "messages.send", [path])

    assert told =~ "It is long, so its text goes as a file. With message.md (84 KB)."
    assert told =~ "Ontic took what looks like a secret out of message.md."

    row = row(pm)
    assert row.files_wait and byte_size(row.body) < 2_000
    assert row.body =~ "This message is long (84 KB). Its whole text is in message.md"
    assert row.body =~ "Read all of this."
    assert [%{"name" => "poller.log"}, %{"name" => "message.md", "id" => id}] = row.files

    {:ok, kept, _mime} = Attachments.locate(id, false)
    assert File.read!(kept) == String.replace(text, "PLANTED-FINDING-0001", "[redacted]")

    # The recipient there reads where the whole text lies.
    assert Files.with_paths(row.body, row.files) =~ "- #{kept} (message.md, 84 KB)"

    # Too much for a message, or without a verdict, and nothing goes.
    huge = String.duplicate("x", 32_000_001)
    assert {:error, why} = Messages.send(pm, "annex/env-pm", huge, "messages.send")
    assert why =~ "a message takes at most 32.0 MB"

    ToolsHelpers.unfinished_secrets()
    assert {:error, why} = Messages.send(pm, "annex/env-pm", text, "messages.send")
    assert why =~ "could not check this long message for secrets, so it was not sent"
    assert row(pm).id == row.id

    # A long text of a personal chat goes to work no more than its files do.
    link!(%{"annex" => ["work"]})
    ToolsHelpers.use_secrets(impl: __MODULE__)
    assert {:error, why} = Messages.send(caller(s.chief), "annex/env-pm", text, "messages.send")
    assert why =~ "A message over 64 KiB goes as a file."
  end

  @tag spec: "ontic.tools.message_files"
  test "a machine that takes no files is named, and one that is away is asked again", %{
    seeded: s,
    dir: dir
  } do
    pm = caller(s.pm)
    log = file!(dir, "a.log", @log)
    send!(pm, "annex/env-pm", [log])
    serve(fn conn, _body -> Plug.Conn.send_resp(conn, 500, "") end)
    :ok = Files.push(peer("annex"))
    assert %{status: :queued, files_wait: true, attempts: 1} = row = row(pm)
    assert DateTime.after?(row.next_attempt_at, DateTime.utc_now())

    Outbox.wake!("annex")
    serve(fn conn, _body -> Plug.Conn.send_resp(conn, 404, "") end)
    :ok = Files.push(peer("annex"))

    assert %{status: :failed, last_error: "annex runs an Ontic that takes no files yet." <> _} =
             Repo.reload(row)
  end

  @tag spec: "ontic.tools.message_files"
  test "a machine that only connects here fetches the files, and then the message", %{
    seeded: s,
    dir: dir
  } do
    pm = caller(s.pm)
    bytes = :crypto.strong_rand_bytes(600_000)
    send!(pm, "annex/env-pm", [file!(dir, "screen.bin", bytes)])
    %{message_id: id} = row = row(pm)
    assert Outbox.pending_for("annex") == []
    assert [%{"message_id" => ^id, "files" => [wire]}] = held = Outbox.files_for("annex")

    # This machine plays annex too, and its outbox answers as the endpoint does.
    serve(fn conn, body ->
      query = Plug.Conn.fetch_query_params(conn).query_params

      case conn.request_path do
        "/peer/v1/outbox/file" ->
          offset = String.to_integer(query["offset"])
          {:ok, piece} = Outbox.file_piece("annex", query["message_id"], query["sha256"], offset)
          Req.Test.json(conn, %{"data" => Base.encode64(piece)})

        "/peer/v1/outbox/ack" ->
          :ok = Outbox.ack!("annex", body["results"])
          Req.Test.json(conn, %{"ok" => true})

        "/peer/v1/outbox/pending" ->
          Req.Test.json(conn, %{"messages" => [], "files" => Outbox.files_for("annex")})
      end
    end)

    # As the peer process asks, which reads the body itself.
    options = [base_url: "http://annex", decode_body: false, retry: false]
    req = Req.new(options ++ Ontic.Env.get(:req_options, []))
    :ok = Files.fetch("homebox", req, held, [:work])
    refute Repo.reload(row).files_wait
    assert [%{"message_id" => ^id, "files" => [^wire]}] = Outbox.pending_for("annex")

    assert {:error, "No message waits for that file."} =
             Outbox.file_piece("annex", id, wire["sha256"], 0)

    assert {:ok, [_kept]} = Files.land("homebox", id, [wire], {:work, pm.session.id})

    # A push brought them first, so what the fetch says of them is old.
    late = [%{"message_id" => id, "status" => "files_failed", "error" => "Gone."}]
    :ok = Outbox.ack!("annex", late)
    assert %{status: :queued, body: "Look at this."} = Repo.reload(row)

    # One that cannot be asked now is asked again, and one that never works is told.
    send!(pm, "annex/env-pm", [file!(dir, "b.log", @log)])
    held = Outbox.files_for("annex")
    serve(fn conn, _body -> Plug.Conn.send_resp(conn, 500, "") end)
    assert Files.fetch("homebox", req, held, [:work]) == :again

    [%{"message_id" => second}] = held
    :ok = Outbox.ack!("annex", [%{hd(late) | "message_id" => second}])
    assert %{status: :failed} = Outbox.get("annex", second)
  end

  @tag spec: "ontic.tools.message_files"
  test "a message from there is read with the path of its file, and never without it", %{
    seeded: s,
    log: log
  } do
    session = start!(s.pm)
    await_event(session, {:session_started, _})
    id = "msg-" <> Ecto.UUID.generate(version: 7)
    wire = %{"name" => "../a b\n.log", "sha256" => sha256(@log), "bytes" => byte_size(@log)}

    message = %{
      instance: "annex",
      domain: :work,
      message_id: id,
      to: session,
      text: "Look at this.",
      via: "messages.send",
      sender_session_id: Ecto.UUID.generate(version: 7),
      sender_name: "Env PM",
      files: [wire]
    }

    missing = "A file of this message did not arrive. Send it again."
    assert {:error, ^missing} = Messages.receive_remote(message)
    file = Map.put(wire, "message_id", id)

    assert {:error, "A file came damaged. Send it again."} =
             Files.take("annex", file, 0, String.duplicate("x", byte_size(@log)))

    # Another machine's piece is another file.
    assert {:ok, _all} = Files.take("nas", file, 0, @log)
    assert {:error, ^missing} = Messages.receive_remote(message)

    assert {:ok, 5} = Files.take("annex", file, 0, binary_part(@log, 0, 5))
    assert {:ok, 5} = Files.take("annex", file, 9, "late")
    assert {:ok, _all} = Files.take("annex", file, 5, binary_part(@log, 5, byte_size(@log) - 5))
    assert {:ok, %{session_id: ^session}} = Messages.receive_remote(message)
    assert {:ok, %{delivery: "duplicate"}} = Messages.receive_remote(message)

    text = prompt!(log, "a b_.log, 1 KB")
    assert [path] = paths_in(text)
    assert File.read!(path) == @log

    for bad <- [%{file | "message_id" => "msg-/../x"}, %{file | "sha256" => "../x"}, %{}],
        do: assert({:error, "That names no file" <> _} = Files.take("annex", bad, 0, "x"))

    # The other machine chooses the id, which never leads out of the folder of its files.
    kept = %{wire | "sha256" => sha256("kept"), "bytes" => 4}
    left = "msg-left"
    assert {:ok, 1} = Files.take("annex", Map.put(kept, "message_id", "msg-x"), 0, "k")
    assert {:ok, 4} = Files.take("annex", Map.put(kept, "message_id", left), 0, "kept")
    :ok = Files.landed("annex", "msg-x/../" <> left)
    assert {:ok, [_kept]} = Files.land("annex", left, [kept], {:work, session})
    assert {:error, ^missing} = Files.land("annex", "msg-x/../" <> left, [kept], {:work, session})
  end

  @tag spec: "ontic.tools.message_files"
  test "a message that is passed on takes its file along", %{seeded: s} do
    link!(%{"annex" => ["work"], "nas" => ["work"]})
    pm = ToolsHelpers.session!(s.pm)

    for {at, ref} <- [{"annex", "app-1"}, {"nas", "app-2"}],
        do: RemoteNotify.register(at, ref, pm)

    id = "msg-" <> Ecto.UUID.generate(version: 7)
    wire = %{"name" => "a.log", "sha256" => sha256(@log), "bytes" => byte_size(@log)}
    {:ok, _all} = Files.take("annex", Map.put(wire, "message_id", id), 0, @log)

    assert {:ok, %{delivery: "passed on"}} =
             Messages.receive_remote(%{
               instance: "annex",
               domain: :work,
               message_id: id,
               to: "nas/app-2",
               text: "Look at this.",
               via: "messages.send",
               sender_session_id: Ecto.UUID.generate(),
               sender_name: "The worker",
               sender_ref: "app-1",
               files: [wire]
             })

    assert [%{target_instance: "nas", files_wait: true, body: "Look at this."} = row] =
             Repo.all(Outbox)

    assert Files.wire(row.files) == [wire]
    assert {:ok, @log} = Files.piece(row, wire["sha256"], 0)
  end
end
