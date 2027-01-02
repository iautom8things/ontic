defmodule Ontic.Parts.Html do
  @moduledoc """
  An HTML widget an agent shows in a reply (ontic.tools.show_part_html):
  its validation, and the one document every frame and capture renders.

  `document/2` always writes Ontic's own head first: the strict CSP meta
  (`csp/0`), the viewport, the seed's `--o-safe-*` tokens for the picker,
  the live Look's CSS when the widget inherits the theme, and the review
  bridge (`priv/parts/picker.js`, `priv/parts/keys.js` and
  `priv/parts/bridge.js`, read at compile time). The agent's HTML follows
  in the body, so none of it runs before the policy holds, and a CSP or
  head of its own lands in the body, where it does nothing. The frame
  (`OnticWeb.PartComponents`) sandboxes the document with scripts alone,
  so it runs at an opaque origin with no cookies, storage or reach into
  Ontic's page.
  """

  alias Ontic.Parts.Source

  @max_bytes 8 * 1024 * 1024
  @size_error "Keep the widget within 8 MiB."
  @min_height 96
  @max_height 1600
  @default_height 320

  @csp "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; " <>
         "img-src data: blob:; font-src data:; media-src data: blob:; connect-src 'none'; " <>
         "frame-src 'none'; worker-src 'none'; object-src 'none'; manifest-src 'none'; " <>
         "form-action 'none'; base-uri 'none'"

  @picker_path Path.expand("../../../priv/parts/picker.js", __DIR__)
  @bridge_path Path.expand("../../../priv/parts/bridge.js", __DIR__)
  @keys_path Path.expand("../../../priv/parts/keys.js", __DIR__)
  @external_resource @picker_path
  @external_resource @keys_path
  @external_resource @bridge_path

  # connect-src does not cover WebRTC, and Chromium and WebKit ignore the directive webrtc 'block', so
  # the script takes it away before the widget runs. This is partial: an inline srcdoc frame inside
  # the widget has a copy of its own. A capture has no UDP at all (`Ontic.Parts.Snap`).
  @no_rtc "delete window.RTCPeerConnection; delete window.webkitRTCPeerConnection;\n"

  # One classic script, so the bridge's names stay out of the widget's
  # globals; picker.js and keys.js are ES modules app.js can import as they are.
  @script "(() => {\n" <>
            @no_rtc <>
            String.replace(File.read!(@picker_path), ~r/^export /m, "") <>
            "\n" <>
            String.replace(File.read!(@keys_path), ~r/^export /m, "") <>
            "\n" <> File.read!(@bridge_path) <> "\n})()"

  @safe_css Ontic.Look.CSS.safe_block()

  def csp, do: @csp
  def max_bytes, do: @max_bytes
  def heights, do: {@min_height, @max_height}

  def schema do
    %{
      "type" => "object",
      "properties" => %{
        "title" => %{
          "type" => "string",
          "description" => "What the widget shows, in a few words."
        },
        "html" => %{
          "type" => "string",
          "description" => "The widget's HTML, CSS and JavaScript. Give either html or path."
        },
        "path" => %{
          "type" => "string",
          "description" => "An .html file to show instead of html."
        },
        "inherit_theme" => %{
          "type" => "boolean",
          "description" =>
            "Give the widget Ontic's look as CSS variables (var(--o-canvas), var(--o-ink), var(--o-edge), var(--o-font-sans) and the rest)."
        },
        "height" => %{
          "type" => "integer",
          "minimum" => @min_height,
          "maximum" => @max_height,
          "description" =>
            "The height to hold before the widget reports its own. The frame then follows the body's height."
        },
        "viewport" => %{
          "type" => "string",
          "enum" => ["desktop", "phone"],
          "description" => "The width it opens at: the reply's width or a 390 px phone."
        }
      },
      "required" => ["title"],
      "additionalProperties" => false
    }
  end

  def validate(spec, opts \\ []) do
    with :ok <- fields(spec),
         {:ok, title} <- string(spec["title"], "/spec/title"),
         {:ok, inherit?} <- boolean(spec, "inherit_theme", "/spec/inherit_theme"),
         {:ok, height} <- given_height(spec["height"]),
         {:ok, viewport} <- viewport(spec["viewport"]),
         {:ok, html, source} <- body(spec, opts),
         :ok <- text(html, source) do
      {:ok,
       %{
         kind: :html,
         title: title,
         html: html,
         inherit_theme: inherit?,
         height: height,
         viewport: viewport,
         source: source
       }}
    else
      {:error, error} = failure ->
        source = opts[:sha256] && opts[:path]

        if source && error.code != "secret_path",
          do: {:error, Map.put(error, :changed?, true)},
          else: failure
    end
  end

  @doc "The height the frame holds before the widget reports its own."
  def height(%{height: height}) when is_integer(height), do: height
  def height(_part), do: @default_height

  @doc "Holds a reported height between 96 and 1600 px."
  def clamp(height) when is_number(height),
    do: height |> round() |> max(@min_height) |> min(@max_height)

  @doc """
  The document a frame or a capture renders. `theme` (`"light"` or
  `"dark"`) bakes the theme in, as a capture needs; a live frame leaves it
  to the bridge, which takes the page's theme on hello. `snap` marks the
  document for a capture, where the bridge posts the body's height to the
  capture's page once fonts are ready. Every document carries the seed-only
  `--o-safe-*` tokens, which no look change reaches, for the picker's ring
  and tag.
  """
  @spec document(map(), keyword()) :: String.t()
  def document(part, opts \\ []) do
    {head, foot} = around(part, opts)
    head <> html(part) <> foot
  end

  # A widget of a linked machine lies in a file.
  defp html(%{html: {:kept, hash}}), do: hash |> Ontic.Fleet.Contents.path() |> File.read!()
  defp html(%{html: html}), do: html

  @doc "What stands before and after a part's HTML in `document/2`."
  @spec around(map(), keyword()) :: {String.t(), String.t()}
  def around(part, opts \\ []) do
    {~s(<!doctype html><html#{root_attrs(opts[:theme], opts[:snap])}><head><meta charset="utf-8">) <>
       ~s(<meta http-equiv="Content-Security-Policy" content="#{@csp}">) <>
       ~s(<meta name="viewport" content="width=device-width,initial-scale=1">) <>
       ~s(<style id="ontic-safe">) <>
       @safe_css <>
       "</style>" <>
       look_style(part) <>
       "<script>" <> @script <> "</script></head><body>", "</body></html>"}
  end

  defp root_attrs(theme, snap?) do
    theme =
      if theme in ["light", "dark"],
        do: ~s( data-theme="#{theme}" style="color-scheme:#{theme}"),
        else: ""

    theme <> if(snap?, do: " data-ontic-snap", else: "")
  end

  defp look_style(%{inherit_theme: true}) do
    ~s(<style id="ontic-look">) <>
      Ontic.Look.Cache.current().css <>
      ":root{color-scheme:light dark;background:var(--o-canvas);color:var(--o-ink);" <>
      "font-family:var(--o-font-sans)}</style>"
  end

  defp look_style(_part), do: ""

  defp fields(spec) when is_map(spec) do
    case Enum.sort(Map.keys(spec) -- ~w(title html path inherit_theme height viewport)) do
      [] -> :ok
      [field | _] -> error("unknown_field", "/spec/" <> field, "Remove this field.")
    end
  end

  defp fields(_spec), do: error("wrong_type", "/spec", "Give an object.")

  defp body(spec, opts) do
    case spec do
      %{"html" => html} when not is_map_key(spec, "path") -> inline(html)
      %{"path" => path} when not is_map_key(spec, "html") -> file(path, opts)
      _ -> error("invalid_html", "/spec", "Give either html or a path.")
    end
  end

  defp inline(html) when is_binary(html) and byte_size(html) <= @max_bytes, do: {:ok, html, nil}
  defp inline(html) when is_binary(html), do: too_large("/spec/html")
  defp inline(_html), do: error("wrong_type", "/spec/html", "Give the HTML as a string.")

  defp file(given, opts) do
    Source.read(given, opts,
      exts: [".html", ".htm"],
      kind: "an .html file",
      max: @max_bytes,
      field: "/spec/path",
      too_large: @size_error
    )
  end

  defp text(html, source) do
    field = if source, do: "/spec/path", else: "/spec/html"

    cond do
      not String.valid?(html) -> error("invalid_html", field, "Give UTF-8 text.")
      String.contains?(html, <<0>>) -> error("invalid_html", field, "Remove the NUL byte.")
      String.trim(html) == "" -> error("invalid_html", field, "Give some HTML.")
      true -> :ok
    end
  end

  defp too_large(field), do: error("too_large", field, @size_error)

  defp string(value, path) when is_binary(value) do
    if String.valid?(value) and String.trim(value) != "",
      do: {:ok, value},
      else: error("wrong_type", path, "Give a nonempty string.")
  end

  defp string(_value, path), do: error("wrong_type", path, "Give a nonempty string.")

  defp boolean(spec, key, path) do
    case Map.get(spec, key, false) do
      value when is_boolean(value) -> {:ok, value}
      _ -> error("wrong_type", path, "Give true or false.")
    end
  end

  defp given_height(nil), do: {:ok, nil}

  defp given_height(height)
       when is_integer(height) and height >= @min_height and height <= @max_height,
       do: {:ok, height}

  defp given_height(_height),
    do: error("wrong_type", "/spec/height", "Give a height from 96 to 1600.")

  defp viewport(nil), do: {:ok, "desktop"}
  defp viewport(value) when value in ["desktop", "phone"], do: {:ok, value}

  defp viewport(_value),
    do: error("unsupported_value", "/spec/viewport", "Choose desktop or phone.")

  defp error(code, path, message), do: {:error, %{code: code, path: path, message: message}}
end
