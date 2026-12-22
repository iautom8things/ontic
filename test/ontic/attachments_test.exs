defmodule Ontic.AttachmentsTest do
  use ExUnit.Case, async: true

  @moduletag :web_threads

  import Ontic.TestTmp, only: [dir!: 1, file!: 1]

  alias Ontic.Attachments

  setup do: Ontic.TestEnv.mark_async()

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCioAAAAASUVORK5CYII="
       )

  @tag spec: "ontic.web.threads.req.image_attachments"
  test "deduplicates images, separates domains, takes any dimensions and refuses other formats" do
    thread = Ecto.UUID.generate()
    scope = {:work, thread}
    assert {:ok, a} = Attachments.put(scope, @png, "paint.png")
    assert {:ok, b} = Attachments.put(scope, @png, "another.png")
    assert {:ok, c} = Attachments.put({:personal, thread}, @png, "paint.png")
    assert {a.id, a.path} == {b.id, b.path}
    refute a.path == c.path
    assert {:ok, @png, "image/png"} = Attachments.read(a.id, true)

    assert {:error, :unsupported} = Attachments.put(scope, "<html>hello</html>", "fake.png")
    <<signature::binary-size(16), _width::32, tail::binary>> = @png

    wide = <<signature::binary, 20_000::32, tail::binary>>
    assert {:ok, %{width: 20_000}} = Attachments.put(scope, wide, "wide.png")

    assert {:error, :dimensions} =
             Attachments.put(scope, <<signature::binary, 0::32, tail::binary>>, "empty.png")
  end

  # Stands in for secret-scan: each "PLANTED-FINDING-0001" is a finding.
  @behaviour Ontic.Secrets
  @impl Ontic.Secrets
  def screen(text, _opts) do
    case :binary.matches(text, "PLANTED-FINDING-0001") do
      [] ->
        :clean

      spans ->
        {:found,
         for {at, length} <- spans do
           %{kind: "api_key", start: String.length(binary_part(text, 0, at)), length: length}
         end}
    end
  end

  describe "put_file/4" do
    @tag spec: "ontic.web.threads.req.file_attachments"
    test "moves any type of file under its hash, extension and type" do
      scope = {:work, Ecto.UUID.generate()}
      pdf = "%PDF-1.7\n1 0 obj\n%%EOF\n"
      path = file!(pdf)

      assert {:ok, a} = Attachments.put_file(scope, path, "../Q3 deck.pdf")
      assert %{mime: "application/pdf", name: "Q3 deck.pdf", scan: :unscanned} = a
      refute File.exists?(path)
      assert {:ok, ^pdf, "application/pdf"} = Attachments.read(a.id, true)
      assert {:ok, again} = Attachments.put_file(scope, file!(pdf), "same.pdf")
      assert again.id == a.id

      binary = <<0, 0, 0, 20, "ftypqt  ", 0, 255>>

      for {bytes, name, ext, mime, scan} <- [
            {binary, "Screen Recording.MOV", "mov", "video/quicktime", :unscanned},
            {binary, "clip.mp4", "mp4", "video/mp4", :unscanned},
            {"PK" <> binary, "src.zip", "zip", "application/zip", :unscanned},
            {binary, "no extension", "bin", "application/octet-stream", :unscanned},
            # A picture the page could not prepare is a file, never image input.
            {binary, "broken.png", "png", "application/octet-stream", :unscanned},
            {"defmodule A do\nend\n", "a.ex", "ex", "text/plain", :clean},
            {"export const a = 1\n", "a.ts", "ts", "text/plain", :clean},
            {"<html></html>", "page.html", "html", "text/plain", :clean},
            {"all: build\n", "Makefile", "txt", "text/plain", :clean},
            {"", "empty.txt", "txt", "text/plain", :clean},
            # Text at the start, not further on.
            {String.duplicate("a", 70_000) <> binary, "mixed.log", "log",
             "application/octet-stream", :unscanned}
          ] do
        assert {:ok, ref} = Attachments.put_file(scope, file!(bytes), name), name
        assert {Path.extname(ref.path), ref.mime, ref.scan} == {"." <> ext, mime, scan}, name
        assert ref.name == name
        assert File.read!(ref.path) == bytes
        assert {:ok, restored} = Attachments.file_ref(ref.id, name, to_string(scan))
        if name != "mixed.log", do: assert(restored == ref)
        assert restored.scan == scan, name
      end
    end

    @tag spec: "ontic.web.threads.req.file_attachments"
    test "stores a recording of hundreds of MB without holding it in memory" do
      path = Path.join(dir!("recording"), "upload")
      file = File.open!(path, [:write, :raw])
      {:ok, _} = :file.position(file, 200_000_000)
      :ok = :file.write(file, "end")
      File.close(file)

      {pid, monitor} =
        spawn_monitor(fn ->
          # Twenty times less than the file, shared binaries included.
          Process.flag(:max_heap_size, %{
            size: div(10_000_000, :erlang.system_info(:wordsize)),
            include_shared_binaries: true,
            error_logger: false
          })

          scope = {:work, Ecto.UUID.generate()}
          exit(Attachments.put_file(scope, path, "Screen Recording.mov"))
        end)

      assert_receive {:DOWN, ^monitor, :process, ^pid, {:ok, ref}}, 60_000
      assert %{bytes: 200_000_003, mime: "video/quicktime", scan: :unscanned} = ref
      assert File.stat!(ref.path).size == 200_000_003
    end

    @tag spec: "ontic.web.threads.req.file_attachments"
    test "screens text for secrets, and attaches text too long to screen unchecked" do
      scope = {:work, Ecto.UUID.generate()}
      Ontic.TestEnv.put(Ontic.Secrets, impl: __MODULE__)
      secret = "key PLANTED-FINDING-0001\nok\n"

      assert {:ok, %{scan: :redacted} = ref} =
               Attachments.put_file(scope, file!(secret), "env.log", sha256: "stale")

      assert {:ok, "key [redacted]\nok\n", "text/plain"} = Attachments.read(ref.id, false)

      assert {:ok, %{scan: :redacted}} = Attachments.file_ref(ref.id, "env.log", "redacted")
      assert {:ok, %{scan: :unscanned}} = Attachments.file_ref(ref.id, "env.log", "unscanned")

      # The start Ontic looks at ends inside a character.
      long = "x" <> secret <> String.duplicate("é", 1_000_000)
      assert {:ok, ref} = Attachments.put_file(scope, file!(long), "long.log")
      assert %{scan: :unscanned, mime: "text/plain"} = ref
      assert File.read!(ref.path) == long

      # The browser's copy of the chip cannot say it was checked.
      for scan <- ["clean", "redacted", nil],
          do: assert({:ok, %{scan: :unscanned}} = Attachments.file_ref(ref.id, "long.log", scan))

      Ontic.TestEnv.put(Ontic.Secrets, impl: Ontic.UnfinishedSecrets)

      assert {:error, :unscreened} =
               Attachments.put_file(scope, file!("plain words\n"), "a.txt")
    end

    @tag spec: "ontic.web.threads.req.file_attachments"
    test "follows no symlink to a file, a thumbnail or a folder" do
      secret = file!("outside the store")
      thread = Ecto.UUID.generate()
      scope = {:work, thread}

      assert {:ok, file} = Attachments.put_file(scope, file!("mine"), "a.txt")
      relink!(file.path, secret)
      assert {:error, :enoent} = Attachments.locate(file.id, false)
      assert :error = Attachments.file_ref(file.id, "a.txt", "clean")

      # Attached again, the bytes replace the link and not its target.
      assert {:ok, ^file} = Attachments.put_file(scope, file!("mine"), "a.txt")
      assert File.lstat!(file.path).type == :regular
      assert File.read!(file.path) == "mine"

      assert {:ok, image} = Attachments.put(scope, @png, "paint.png")
      relink!(image.path, secret)
      assert {:ok, ^image} = Attachments.put(scope, @png, "paint.png")
      File.ln_s!(secret, image.path <> ".thumb.jpg")
      assert {:ok, @png, "image/png"} = Attachments.read(image.id, true)
      assert File.read!(secret) == "outside the store"

      state = dir!("state")
      paths = Ontic.Env.fetch!(Ontic.Paths)
      Ontic.TestEnv.put(Ontic.Paths, Keyword.put(paths, :state, state))
      elsewhere = dir!("elsewhere")
      File.mkdir_p!(Path.join(state, "attachments/work"))

      for link <- ["attachments/work/" <> thread, "attachments/personal"] do
        File.ln_s!(elsewhere, Path.join(state, link))
      end

      for scope <- [scope, {:personal, thread}] do
        assert {:error, :symlink} = Attachments.put(scope, @png, "paint.png")
        assert {:error, :symlink} = Attachments.put_file(scope, file!("mine"), "a.txt")
      end

      assert File.ls!(elsewhere) == []
    end
  end

  defp relink!(path, target) do
    File.rm!(path)
    File.ln_s!(target, path)
  end
end
