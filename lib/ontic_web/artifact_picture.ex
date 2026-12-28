defmodule OnticWeb.ArtifactPicture do
  @moduledoc """
  What the small picture of a chart or a note shows (ontic.artifacts.thumbs): the markup its
  preview has, in Ontic's own styles, as a page for `Ontic.Parts.Snap`. The other pictures are
  drawn from the artifact's own HTML.
  """
  use OnticWeb, :html

  alias OnticWeb.{Markdown, PartComponents}

  # What a picture cannot be tapped for.
  @still "html,body{margin:0;overflow:hidden;background:var(--o-canvas);color:var(--o-ink);" <>
           "font-family:var(--o-font-sans)}.o-chart button,.o-chart [role=radiogroup]{display:none}"

  @doc "The page of a chart's part, or :error when its data cannot be shown."
  @spec chart(map()) :: {:ok, map()} | :error
  def chart(%{input: input, ref: ref}) do
    entry = %{id: "picture", input: input, ref: ref, mode: "chart"}

    with {:ok, chart} <- PartComponents.validate(entry) do
      assigns = %{entry: Map.put(entry, :validation, {:ok, chart})}

      page(~H"""
      <div class="p-6"><PartComponents.part entry={@entry} reader /></div>
      """)
    else
      {:error, _why} -> :error
    end
  end

  @doc "The page of a note's Markdown."
  @spec note(String.t()) :: {:ok, map()} | :error
  def note(text) do
    assigns = %{prose: Markdown.to_html(text, id: "picture")}

    page(~H"""
    <div class="md-prose px-8 py-6 text-body text-ink">{Phoenix.HTML.raw(@prose)}</div>
    """)
  end

  defp styles do
    Ontic.Env.get(:picture_styles) ||
      Application.app_dir(:ontic, "priv/static/assets/css/app.css")
  end

  # The look comes after the styles, as on a page, so the owner's own colors win.
  defp page(body) do
    with {:ok, css} <- File.read(styles()) do
      look = Ontic.Look.Cache.current().css
      body = body |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
      {:ok, %{html: "<style>#{css}</style><style>#{look}#{@still}</style>" <> body}}
    else
      {:error, _none} -> :error
    end
  end
end
