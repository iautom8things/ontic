defmodule Ontic.Attachments do
  @moduledoc """
  Content-addressed attachments for one thread and domain: images through
  `put/4`, and any other file through `put_file/4`
  (ontic.web.threads.req.file_attachments). No size and no type is refused.
  A picture too large to go to a harness as image input still attaches, and
  its path goes instead (`Ontic.Harness.Command`).
  """

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Paths, Repo}
  alias Ontic.Ops.Disk
  alias Ontic.Sessions.Session

  # The largest picture a harness takes as image input and Artifacts previews.
  @max_bytes 8_000_000
  @max_dimension 8192
  @max_thumbnail_bytes 300_000
  @thumbnail_edge 512
  @types %{
    "png" => "image/png",
    "jpg" => "image/jpeg",
    "gif" => "image/gif",
    "webp" => "image/webp",
    "svg" => "image/svg+xml"
  }
  # A GIF may move, so it is never drawn again.
  @drawn ["image/png", "image/jpeg", "image/webp"]
  @id ~r/\A(work|personal)-([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})-([a-f0-9]{64})\.(png|jpg|gif|webp|svg)\z/
  @any_id ~r/\A(work|personal)-([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})-([a-f0-9]{64})\.([a-z0-9]{1,16})\z/

  # secret-scan takes about a second per MB on a busy Mac and the page waits
  # for it, so longer text attaches unchecked and its chip says so.
  @screen_bytes 2_000_000
  @head_bytes 65_536

  def message(:unsupported), do: "Choose a PNG, JPEG, WebP, GIF or SVG image."
  def message(_reason), do: "This image could not be saved. Try adding it again."

  def file_message({:writer_failure, :enospc}), do: file_message(:enospc)

  def file_message(:enospc),
    do: "The disk is full, so this file was not saved. Free some space, then add it again."

  def file_message(:unscreened),
    do: "Ontic could not check this file for secrets, so it was not attached. Try again."

  def file_message(_reason), do: "This file could not be saved. Try adding it again."

  @doc "The largest picture a harness takes as image input and Artifacts previews, in bytes."
  def max_bytes, do: @max_bytes

  @doc "The longest edge of such a picture, in pixels."
  def max_dimension, do: @max_dimension

  @doc "One prepared picture with its thumbnail (`split_upload/1`), in bytes."
  def upload_bytes, do: @max_bytes + @max_thumbnail_bytes + 12

  # A project thread's images stay in its own scope, apart from its PM's
  # canonical chat and its sibling threads.
  def scope(%{kind: :chat, domain: domain, thread_id: "" <> thread_id}), do: {domain, thread_id}
  def scope(%{kind: :chat, domain: domain, agent_id: agent}), do: {domain, agent}

  def scope(%{kind: :worker, domain: domain, ticket_ref: ref}) when is_binary(ref) do
    <<id::binary-size(16), _::binary>> = :crypto.hash(:sha256, "worker:" <> ref)
    {:ok, id} = Ecto.UUID.cast(id)
    {domain, id}
  end

  def scope(%{domain: domain, id: id}), do: {domain, id}

  def in_scope?(%{id: id}, {domain, thread}),
    do: String.starts_with?(id, "#{domain}-#{thread}-")

  def history_session(%{"id" => id, "home" => home}, harness) do
    Repo.one(
      from s in Session,
        where:
          s.harness == ^harness and s.harness_session_id == ^id and s.pointer["home"] == ^home,
        order_by: [desc: s.inserted_at],
        limit: 1
    )
  end

  def history_session(_pointer, _harness), do: nil

  def local_ref(%Session{} = session, path) do
    {domain, thread} = scope(session)
    file = Path.basename(path)
    id = "#{domain}-#{thread}-#{file}"

    with true <- Regex.match?(@id, id),
         true <- Path.join(Paths.attachments_dir(domain, thread), file) == path,
         {:ok, bytes, mime} <- read(id, false),
         {:ok, _ext, width, height} <- inspect_image(bytes) do
      [%{id: id, path: path, mime: mime, width: width, height: height, name: "Attached image"}]
    else
      _ -> []
    end
  end

  def local_ref(nil, _path), do: []

  def with_sources(info, []), do: info
  def with_sources(info, sources), do: Map.put(info, :image_sources, sources)

  @doc """
  Whether a call's image blocks show in the thread as it inspects them: a
  `Read` or `view_image` of a picture does, but `thread.show_part`'s never
  do, since they are the agent's own drafts of a part it shows itself.
  `name` is the harness's tool name or the dotted one.
  """
  @spec inline_images?(String.t() | nil) :: boolean()
  def inline_images?(name) when is_binary(name) do
    bare = String.replace_prefix(name, "mcp__", "") |> String.replace_prefix("mcp_", "")
    bare = bare |> String.replace_prefix("ontic__", "") |> String.replace_prefix("ontic_", "")
    bare not in ["thread.show_part", "thread_show_part"]
  end

  def inline_images?(_name), do: true

  def image_sources(blocks) do
    Enum.flat_map(List.wrap(blocks), fn
      %{"type" => "image", "source" => %{"type" => "base64", "data" => data}}
      when is_binary(data) ->
        [{:base64, data}]

      %{"type" => "image", "data" => data} when is_binary(data) ->
        [{:base64, data}]

      _ ->
        []
    end)
  end

  def store_sources(nil, _sources, _name), do: []

  # A tool result's pictures are held in memory whole, so together they stop
  # at `max_bytes/0`.
  def store_sources(%Session{} = session, sources, name) do
    {images, _size} =
      Enum.reduce(sources, {[], 0}, fn
        {:base64, data}, {images, size} ->
          with true <- size + div(byte_size(data) * 3, 4) <= @max_bytes + 2,
               {:ok, bytes} <- Base.decode64(data),
               {:ok, ref} <- put(scope(session), bytes, name) do
            {[ref | images], size + byte_size(bytes)}
          else
            _ -> {images, size}
          end

        {:path, path}, {images, size} ->
          case Ontic.Tools.Thread.image(session, path) do
            {:ok, ref} -> {[ref | images], size}
            {:error, _reason} -> {images, size}
          end
      end)

    Enum.reverse(images)
  end

  @shows ~w(thread.show_image ontic__thread_show_image ontic__thread.show_image
             media.generate_image ontic__media_generate_image ontic__media.generate_image)

  @doc "Whether `tool` shows the owner a picture on purpose, where a read of a file only draws it."
  @spec shows?(String.t() | nil) :: boolean()
  def shows?("mcp__" <> tool), do: tool in @shows
  def shows?(tool), do: tool in @shows

  @doc """
  The image an explicit display call showed, with its caption, read from
  its output: `thread.show_image`'s, and `media.generate_image`'s when it
  showed one. Any other call, or an output that is not one, gives `%{}`.
  """
  @spec shown_image(String.t() | nil, term()) :: map()
  def shown_image(tool, output) when tool in @shows and is_binary(output) do
    with {:ok, %{"image" => %{"id" => id, "name" => name, "mime" => mime} = image} = result} <-
           Jason.decode(output),
         true <- is_binary(id) and is_binary(name) and is_binary(mime),
         true <- Regex.match?(@id, id),
         true <- mime == "image/svg+xml" or valid_dimensions?(image) do
      %{images: [normalize(image)], caption: result["caption"]}
    else
      _ -> %{}
    end
  end

  def shown_image(_tool, _output), do: %{}

  defp valid_dimensions?(%{"width" => width, "height" => height}),
    do: is_integer(width) and width > 0 and is_integer(height) and height > 0

  defp valid_dimensions?(_image), do: false

  def split_upload(<<"ONTICIMG", size::32, thumb::binary-size(size), image::binary>>)
      when size <= @max_thumbnail_bytes,
      do: {image, thumb}

  def split_upload(bytes), do: {bytes, nil}

  def put({domain, thread}, bytes, name, thumb \\ nil) do
    with {:ok, ext, width, height} <- measure(bytes),
         {:ok, thread} <- Ecto.UUID.cast(thread) do
      file = sha256(bytes) <> "." <> ext

      with {:ok, dir} <- store_dir(domain, thread),
           path = Path.join(dir, file),
           :ok <- write_once(path, bytes),
           :ok <- store_thumbnail(path, ext, thumb) do
        {:ok,
         %{
           id: "#{domain}-#{thread}-#{file}",
           path: path,
           mime: Map.fetch!(@types, ext),
           width: width,
           height: height,
           name: Path.basename(name)
         }}
      end
    end
  end

  @doc """
  Stores the file at `path` as the picture it is, else as any other file, such as an
  SVG that opens with a comment or a DOCTYPE.
  """
  @spec add({atom() | String.t(), String.t()}, Path.t(), String.t()) ::
          {:image | :file, map()} | {:error, term()}
  def add(scope, path, name) do
    with {:ok, bytes} <- File.read(path) do
      {image, thumb} = split_upload(bytes)

      with {:error, _reason} <- put(scope, image, name, thumb),
           :ok <- File.write(path, image),
           {:ok, ref} <- put_file(scope, path, name) do
        {:file, ref}
      else
        {:ok, ref} -> {:image, Map.put(ref, :bytes, byte_size(image))}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Stores the file at `path` that another machine sent. A picture is small enough to
  read whole, anything longer is stored as the file it is.
  """
  @spec receive_file({atom() | String.t(), String.t()}, Path.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def receive_file(scope, path, name) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path) do
      stored = if size > @max_bytes, do: put_file(scope, path, name), else: add(scope, path, name)
      with {kind, ref} when kind in [:ok, :image, :file] <- stored, do: {:ok, ref}
    end
  end

  @doc """
  Stores the file at `path`, any type and any size, for `{domain, thread}`
  under its SHA-256 and its own extension, and returns its reference with the
  client's `name`, `bytes` and `scan`. The file moves: nothing is left at
  `path`, and a rename stores gigabytes at once.

  Text (valid UTF-8 with no NUL byte, whatever its extension) of up to 2 MB
  goes through `Ontic.Secrets` first, which reads `:clean`, or `:redacted`
  when a finding was replaced before the file was stored. Longer text, a PDF
  and any other file read `:unscanned`.

  `:sha256` in `opts` is the file's hash in lower-case hex when the caller has
  it, as `OnticWeb.UploadWriter` does. Otherwise the file is read once more. With `text: true`
  the file is text for the caller, which shows it as such, so it is checked as text whatever its
  first bytes say, and one that is no text is `{:error, :unscreened}`.
  """
  @spec put_file({atom() | String.t(), String.t()}, Path.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, :unscreened | term()}
  def put_file({domain, thread}, path, name, opts \\ []) do
    with {:ok, thread} <- Ecto.UUID.cast(thread),
         {:ok, kind} <- if(opts[:text], do: text_kind(path), else: kind(path)),
         {:ok, kind, scan, hash} <- screen(kind, path, opts[:sha256]),
         true <- (!opts[:text] or kind != :binary) || {:error, :unscreened},
         {:ok, dir} <- store_dir(domain, thread),
         file = hash <> "." <> extension(name, kind),
         stored = Path.join(dir, file),
         :ok <- move_once(path, stored) do
      describe("#{domain}-#{thread}-#{file}", stored, name, kind, scan)
    end
  end

  @doc """
  The files another machine names for a message, as `receive_file/3` answered them: only those
  `scope` took, by what is stored and never by a path that was sent.
  """
  @spec taken(term(), {atom() | String.t(), String.t()}) :: [map()]
  def taken(sent, scope) when is_list(sent) do
    for %{"id" => id, "name" => name} = file when is_binary(id) and is_binary(name) <- sent,
        in_scope?(%{id: id}, scope),
        {:ok, path, mime} <- [locate(id, false)],
        do: %{
          id: id,
          path: path,
          mime: mime,
          name: Path.basename(name),
          width: file["width"],
          height: file["height"]
        }
  end

  def taken(_none, _scope), do: []

  @doc """
  The attachment `ref` for `{domain, thread}` too, with its thumbnail, as the first message
  of a thread opened from another one needs it. A stored file never changes, so it is linked
  where the disk can, and gigabytes take no time.
  """
  @spec share(map(), {atom() | String.t(), String.t()}) :: {:ok, map()} | {:error, term()}
  def share(%{id: id} = ref, {domain, thread}) do
    with {:ok, from} <- stored_path(id),
         {:ok, dir} <- store_dir(domain, thread),
         file = Path.basename(from),
         to = Path.join(dir, file),
         :ok <- link_once(from, to) do
      if stored?(from <> ".thumb.jpg"), do: link_once(from <> ".thumb.jpg", to <> ".thumb.jpg")
      {:ok, %{ref | id: "#{domain}-#{thread}-#{file}", path: to}}
    end
  end

  defp link_once(from, to) do
    cond do
      stored?(to) -> :ok
      File.ln(from, to) == :ok -> :ok
      true -> copy(from, to)
    end
  end

  defp copy(from, to) do
    temp = to <> "." <> Ecto.UUID.generate()

    try do
      with :ok <- File.cp(from, temp), do: File.rename(temp, to)
    after
      File.rm(temp)
    end
  end

  @doc """
  The reference of a file already stored under `id`, named `name`, as
  `put_file/4` returned it, or `:error` when no such file is stored. A chip
  restored after a reload reads its file through it, with the `scan` it had.
  Only text short enough to have been checked can still read as checked.
  """
  @spec file_ref(String.t(), String.t(), String.t() | nil) :: {:ok, map()} | :error
  def file_ref(id, name, scan) do
    with {:ok, path} <- stored_path(id),
         {:ok, kind} <- kind(path),
         scan = restored_scan(kind, scan),
         {:ok, ref} <- describe(id, path, name, kind, scan) do
      {:ok, ref}
    else
      _ -> :error
    end
  end

  defp restored_scan(:text, "clean"), do: :clean
  defp restored_scan(:text, "redacted"), do: :redacted
  defp restored_scan(_kind, _scan), do: :unscanned

  defp describe(id, path, name, kind, scan) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path) do
      name = Path.basename(name)

      {:ok,
       %{
         id: id,
         path: path,
         mime: mime(kind, name),
         name: name,
         width: nil,
         height: nil,
         bytes: size,
         scan: scan
       }}
    end
  end

  # What a file is, by the start of its bytes and never by its name.
  defp kind(path) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.lstat(path),
         {:ok, head} <- Disk.head(path, @head_bytes) do
      cond do
        String.starts_with?(head, "%PDF-") -> {:ok, :pdf}
        not text_start?(head, size) -> {:ok, :binary}
        size <= @screen_bytes -> {:ok, :text}
        true -> {:ok, :long_text}
      end
    else
      {:ok, _not_a_file} -> {:error, :enoent}
      error -> error
    end
  end

  defp text_kind(path) do
    with {:ok, %File.Stat{size: size}} <- File.stat(path),
         do: {:ok, if(size <= @screen_bytes, do: :text, else: :long_text)}
  end

  defp text?(bytes), do: String.valid?(bytes) and not String.contains?(bytes, <<0>>)

  # The cut can fall inside a character of up to four bytes.
  defp text_start?(head, size) when size <= byte_size(head), do: text?(head)

  defp text_start?(head, _size),
    do: Enum.any?(0..3, &text?(binary_part(head, 0, byte_size(head) - &1)))

  # Only `put/4` names an image type: a harness takes those as image input and
  # the thread draws them, so a picture attached as a file never carries one.
  defp mime(:pdf, _name), do: "application/pdf"

  defp mime(:binary, name) do
    case MIME.from_path(name) do
      "image/" <> _ -> "application/octet-stream"
      "text/" <> _ -> "application/octet-stream"
      mime -> mime
    end
  end

  defp mime(_text, _name), do: "text/plain"

  defp extension(name, kind) do
    case {Regex.run(~r/\.([a-z0-9]{1,16})\z/, String.downcase(name)), kind} do
      {[_, ext], _kind} -> ext
      {nil, :pdf} -> "pdf"
      {nil, :binary} -> "bin"
      {nil, _text} -> "txt"
    end
  end

  defp screen(:text, path, hash) do
    with {:ok, text} <- Disk.read_bounded(path, @screen_bytes) do
      if text?(text),
        do: screen_text(text, path, hash),
        else: screen(:binary, path, hash)
    end
  end

  defp screen(kind, path, hash), do: {:ok, kind, :unscanned, hash || sha256_file(path)}

  defp screen_text(text, path, hash) do
    case Ontic.Secrets.screen(text) do
      :clean ->
        {:ok, :text, :clean, hash || sha256(text)}

      {:found, findings} ->
        text = Ontic.Secrets.redact(text, findings)
        with :ok <- File.write(path, text), do: {:ok, :text, :redacted, sha256(text)}

      {:error, _reason} ->
        {:error, :unscreened}
    end
  end

  defp sha256(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp sha256_file(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  # Bytes already stored under their hash stay, and the new copy goes.
  defp move_once(from, to), do: if(stored?(to), do: File.rm(from), else: Disk.move(from, to))

  # A link in the store could lead anywhere, so none is followed: not to a
  # file, nor to a thread's or a domain's folder.
  defp stored?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  defp real_dir(dir) do
    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, _link} -> {:error, :symlink}
      error -> error
    end
  end

  defp store_dir(domain, thread) do
    dir = Paths.attachments_dir(domain, thread)
    parent = Path.dirname(dir)

    with :ok <- File.mkdir_p(parent),
         :ok <- real_dir(parent),
         :ok <- File.mkdir_p(dir),
         :ok <- real_dir(dir),
         do: {:ok, dir}
  end

  defp stored_path(id) do
    with [_, domain, thread, hash, ext] <- Regex.run(@any_id, id),
         dir = Paths.attachments_dir(domain, thread),
         path = Path.join(dir, hash <> "." <> ext),
         :ok <- real_dir(Path.dirname(dir)),
         :ok <- real_dir(dir),
         true <- stored?(path) do
      {:ok, path}
    else
      _ -> {:error, :enoent}
    end
  end

  @doc """
  Where the attachment `id`, or its thumbnail when it has one, is stored, and
  its type. It reads as an image only when its first bytes say so too.
  """
  @spec locate(String.t(), boolean()) :: {:ok, Path.t(), String.t()} | {:error, term()}
  def locate(id, thumbnail?) do
    with {:ok, path} <- stored_path(id) do
      thumb = path <> ".thumb.jpg"

      if thumbnail? and stored?(thumb),
        do: {:ok, thumb, @types["jpg"]},
        else: with({:ok, mime} <- stored_mime(path), do: {:ok, path, mime})
    end
  end

  # A picture this light goes as it is.
  @light_bytes 100_000

  @doc """
  `locate/2` of the picture `id` at the size a thread shows it, in twice the pixels for a
  sharp screen: its thumbnail, or one drawn now and kept beside it. The picture itself when
  it is light, or when none could be drawn.
  """
  @spec small(String.t()) :: {:ok, Path.t(), String.t()} | {:error, term()}
  def small(id) do
    with {:ok, path, mime} <- locate(id, true) do
      small = path <> ".small.png"

      cond do
        String.ends_with?(path, ".thumb.jpg") or mime not in @drawn -> {:ok, path, mime}
        File.stat!(path).size <= @light_bytes -> {:ok, path, mime}
        stored?(small) or draw_small(path, mime, small) == :ok -> {:ok, small, @types["png"]}
        true -> {:ok, path, mime}
      end
    end
  end

  defp draw_small(path, mime, small) do
    with {:ok, bytes} <- File.read(path),
         {:ok, _ext, width, height} <- measure(bytes) do
      scale = min(1, @thumbnail_edge / max(width, height))
      {w, h} = {max(1, round(width * scale)), max(1, round(height * scale))}

      html =
        "<style>html,body{margin:0;overflow:hidden}img{display:block;width:100vw;height:100vh}</style>" <>
          ~s(<img src="data:#{mime};base64,#{Base.encode64(bytes)}" alt="">)

      snap = Ontic.Env.get(:part_snap, Ontic.Parts.Snap)
      doc = Ontic.Parts.Html.document(%{html: html})
      shot = &[width: w, height: h, dpr: &1, theme: "light", slot: :caller]

      # A photo in twice the pixels can weigh as much as the photo.
      with {:ok, png} <- snap.capture(doc, shot.(if(width >= 2 * w, do: 2, else: 1))),
           {:ok, png} <-
             if(byte_size(png) > @max_thumbnail_bytes,
               do: snap.capture(doc, shot.(1)),
               else: {:ok, png}
             ),
           true <- byte_size(png) < byte_size(bytes),
           do: write_once(small, png)
    end
  end

  defp stored_mime(path) do
    with {:ok, head} <- Disk.head(path, @head_bytes) do
      ext = image_ext(head)

      if ext != nil and Path.extname(path) == "." <> ext,
        do: {:ok, @types[ext]},
        else: with({:ok, kind} <- kind(path), do: {:ok, mime(kind, path)})
    end
  end

  defp image_ext(<<137, "PNG\r\n", 26, 10, _::binary>>), do: "png"
  defp image_ext(<<"GIF8", _::binary>>), do: "gif"
  defp image_ext(<<255, 216, 255, _::binary>>), do: "jpg"
  defp image_ext(<<"RIFF", _size::32, "WEBP", _::binary>>), do: "webp"
  defp image_ext(head), do: if(svg?(head), do: "svg")

  def read(id, thumbnail?) do
    with {:ok, path, mime} <- locate(id, thumbnail?),
         {:ok, bytes} <- File.read(path),
         do: {:ok, bytes, mime}
  end

  # One that lies on another of the owner's machines comes through this one.
  def href(%{instance: name} = ref) when is_binary(name),
    do: "/instances/" <> URI.encode(name, &URI.char_unreserved?/1) <> href(%{ref | instance: nil})

  def href(%{id: id, mime: "image/" <> _}), do: "/files/a/" <> id

  def href(%{id: id, name: name}),
    do: "/files/a/" <> id <> "?" <> URI.encode_query(name: name)

  def image?(%{mime: "image/" <> _}), do: true
  def image?(_ref), do: false

  def normalize(%{"id" => id, "mime" => mime, "name" => name} = ref) do
    %{
      id: id,
      path: ref["path"],
      mime: mime,
      name: name,
      width: ref["width"],
      height: ref["height"]
    }
  end

  def normalize(%{id: _} = ref), do: ref

  defp store_thumbnail(path, ext, thumb)
       when ext != "svg" and is_binary(thumb) and byte_size(thumb) <= @max_thumbnail_bytes do
    case inspect_image(thumb) do
      {:ok, "jpg", width, height} when max(width, height) <= @thumbnail_edge ->
        write_once(path <> ".thumb.jpg", thumb)

      _ ->
        :ok
    end
  end

  defp store_thumbnail(_path, _ext, _thumb), do: :ok

  # Publish complete bytes. The rename replaces a link left at `path`.
  defp write_once(path, bytes) do
    if stored?(path) do
      :ok
    else
      temp = path <> "." <> Ecto.UUID.generate()

      try do
        with :ok <- File.write(temp, bytes, [:binary, :exclusive]), do: File.rename(temp, path)
      after
        File.rm(temp)
      end
    end
  end

  @doc "An image's type and dimensions, refusing one over `max_dimension/0`."
  def inspect_image(bytes) do
    with {:ok, _ext, width, height} = image <- measure(bytes) do
      if max(width || 1, height || 1) <= @max_dimension, do: image, else: {:error, :dimensions}
    end
  end

  defp measure(bytes) do
    case dimensions(bytes) do
      nil -> {:error, :unsupported}
      {_ext, w, h} when w == 0 or h == 0 -> {:error, :dimensions}
      {ext, w, h} -> {:ok, ext, w, h}
    end
  end

  defp dimensions(<<137, "PNG\r\n", 26, 10, 13::32, "IHDR", w::32, h::32, _::binary>>),
    do: {"png", w, h}

  defp dimensions(<<"GIF", version::binary-size(3), w::little-16, h::little-16, _::binary>>)
       when version in ["87a", "89a"],
       do: {"gif", w, h}

  defp dimensions(<<255, 216, rest::binary>>), do: jpeg(rest)

  defp dimensions(<<"RIFF", size::little-32, "WEBP", rest::binary>>)
       when size == byte_size(rest) + 4,
       do: webp(rest)

  defp dimensions(bytes), do: if(svg?(bytes), do: {"svg", nil, nil})

  defp svg?(bytes) do
    prefix = binary_part(bytes, 0, min(byte_size(bytes), 4096))
    Regex.match?(~r/\A(?:\xEF\xBB\xBF)?\s*(?:<\?xml[^>]*>\s*)?<svg(?:\s|\/?>)/, prefix)
  end

  @start_of_frame [0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF]
  defp jpeg(<<0xFF, rest::binary>>), do: jpeg_marker(rest)
  defp jpeg(_), do: nil

  defp jpeg_marker(<<0xFF, rest::binary>>), do: jpeg_marker(rest)

  defp jpeg_marker(<<marker, size::16, _precision, h::16, w::16, _::binary>>)
       when marker in @start_of_frame and size >= 8,
       do: {"jpg", w, h}

  defp jpeg_marker(<<marker, rest::binary>>) when marker in 0xD0..0xD7 or marker == 0x01,
    do: jpeg(rest)

  defp jpeg_marker(<<marker, size::16, rest::binary>>)
       when marker not in [0, 0xD9, 0xDA] and size >= 2 and byte_size(rest) >= size - 2 do
    <<_::binary-size(size - 2), tail::binary>> = rest
    jpeg(tail)
  end

  defp jpeg_marker(_), do: nil

  defp webp(<<"VP8X", 10::little-32, _::32, w::little-24, h::little-24, _::binary>>),
    do: {"webp", w + 1, h + 1}

  defp webp(<<"VP8L", _::32, 0x2F, bits::little-32, _::binary>>) do
    import Bitwise
    {"webp", (bits &&& 0x3FFF) + 1, (bits >>> 14 &&& 0x3FFF) + 1}
  end

  defp webp(<<"VP8 ", _::32, _::24, 0x9D, 0x01, 0x2A, w::little-16, h::little-16, _::binary>>) do
    import Bitwise
    {"webp", w &&& 0x3FFF, h &&& 0x3FFF}
  end

  defp webp(_), do: nil
end
