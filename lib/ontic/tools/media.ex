defmodule Ontic.Tools.Media do
  @moduledoc """
  The media family (ontic.tools.generate_image): `media.generate_image`
  makes an image on the backend the owner set (`Ontic.ImageGen`) and shows it
  in the calling thread the way `thread.show_image` does, once.

  It rides with `thread.show_image`'s grant (`Ontic.Tools.grants?/2`), and
  `Ontic.Tools.list/1` lists it only for a session whose thread has a
  backend, so it adds nothing to an agent's tools while image generation
  is off. Each reference image passes the same secret-path rule as
  `thread.show_image`, checked on the path as given and its real path, and
  is copied into the thread's attachments before the backend reads it. The
  image lands in `Ontic.Attachments` for the thread's scope; the turn's end
  links it as an artifact node (`Ontic.Turns`). The runner is
  `config :ontic, Ontic.ImageGen, runner: module_or_fun`, so tests never
  start a CLI.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Attachments, ImageGen}
  alias Ontic.Tools.Thread

  @max_references 4
  @ratios ~w(1:1 3:2 2:3 4:3 3:4 16:9 9:16)

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "media.generate_image",
        "Make an image from a prompt on #{Ontic.Identity.display_name()}'s own image subscription and show it to them in this thread. Give reference_images to edit or draw from images on disk. You get back the image's path for later use; do not describe the image again.",
        %{
          "prompt" => str("What the image shows, in detail."),
          "reference_images" =>
            strs(
              "Up to #{@max_references} image paths to edit or draw from, absolute or relative to your working folder."
            ),
          "aspect_ratio" => enum(@ratios, "The shape. Default: what the backend picks."),
          "transparent_background" => bool("Ask for a transparent background."),
          "caption" => str("A short caption shown with the image."),
          "show" => bool("Show the image in the thread. Default: true.")
        },
        ["prompt"]
      )
    ]
  end

  @doc "Whether the session's thread has an image backend, so the tool is listed."
  @spec available?(String.t(), Ontic.Tools.Context.t()) :: boolean()
  def available?("media.generate_image", ctx), do: ImageGen.available?(domain(ctx))
  def available?(_name, _ctx), do: true

  @impl Ontic.Tools
  def call("media.generate_image", args, ctx) do
    with {:ok, prompt} <- prompt(args["prompt"]),
         {:ok, backend} <- backend(ctx),
         {:ok, refs} <- references(ctx.session, args["reference_images"]),
         {:ok, made} <- run(backend, request(prompt, refs, args)),
         {:ok, image} <- keep(ctx.session, made) do
      caption = caption(args["caption"])
      answer = %{path: image.path, link: Attachments.href(image), caption: caption}

      # copy: agent
      {:ok,
       if args["show"] == false do
         Map.put(answer, :saved, "Saved, not shown. Show it later with thread.show_image.")
       else
         Map.merge(answer, %{
           shown: "Shown to #{Ontic.Identity.display_name()}. Do not describe the image again.",
           image: Map.delete(image, :path)
         })
       end}
    end
  end

  defp prompt(prompt) when is_binary(prompt) do
    case String.trim(prompt) do
      "" -> {:error, "Give a prompt."}
      text -> {:ok, text}
    end
  end

  defp prompt(_prompt), do: {:error, "Give a prompt."}

  defp backend(ctx) do
    case ImageGen.resolve(domain(ctx)) do
      nil ->
        {:error,
         "Image generation is off for this thread. #{Ontic.Identity.display_name()} can turn it on in Settings."}

      backend ->
        {:ok, backend}
    end
  end

  # The thread's own domain decides, so a personal thread never reaches a
  # work profile.
  defp domain(%{session: %{domain: domain}}) when domain in [:work, :personal], do: domain
  defp domain(%{scope: {:agent, domain}}), do: domain

  defp references(_session, nil), do: {:ok, []}
  defp references(_session, []), do: {:ok, []}

  defp references(session, paths) when is_list(paths) and length(paths) <= @max_references do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
      case Thread.image(session, path) do
        {:ok, ref} -> {:cont, {:ok, acc ++ [ref.path]}}
        {:error, why} -> {:halt, {:error, "#{path}: #{why}"}}
      end
    end)
  end

  defp references(_session, _paths),
    do: {:error, "reference_images takes up to #{@max_references} image paths."}

  defp request(prompt, refs, args) do
    %{
      prompt: prompt,
      references: refs,
      aspect_ratio: if(args["aspect_ratio"] in @ratios, do: args["aspect_ratio"]),
      transparent_background: args["transparent_background"] == true
    }
  end

  defp run(backend, request) do
    case Ontic.Env.get(ImageGen, [])[:runner] || ImageGen.Runner do
      fun when is_function(fun, 2) -> fun.(backend, request)
      module -> module.run(backend, request)
    end
  end

  # The image the backend made, kept in the thread's attachments.
  defp keep(session, bytes) do
    case Attachments.put(Attachments.scope(session), bytes, "Generated image") do
      {:ok, ref} -> {:ok, ref}
      {:error, reason} when is_atom(reason) -> {:error, Attachments.message(reason)}
      {:error, _reason} -> {:error, "The image could not be saved."}
    end
  end

  defp caption(text) when is_binary(text) and text != "", do: String.slice(text, 0, 500)
  defp caption(_text), do: nil
end
