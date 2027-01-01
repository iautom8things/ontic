defmodule Ontic.Tools.MediaTest do
  # media.generate_image with a stubbed runner: it rides with
  # thread.show_image's grant, is listed only while the thread has an image
  # backend, checks reference images with show_image's secret rule, keeps
  # the image in the thread's attachments and shows it once.
  use Ontic.DataCase, async: true, group: :logins

  @moduletag :tools

  import Ontic.ToolsHelpers

  alias Ontic.{Attachments, Domains, ImageGen, Tools}

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aCioAAAAASUVORK5CYII="
       )

  setup :clean_secrets

  setup do
    seeded = seed!()
    root = Ontic.TestTmp.dir!("media-registry")
    dir = Path.join(root, "codex-profiles")
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "config.json"),
      Jason.encode!(%{"profiles" => %{"home" => %{"config_dir" => Path.join(root, "home")}}})
    )

    Ontic.TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)
    {:ok, _row} = Domains.set_profile_domain(:owner, {:codex, "home"}, :personal)
    {:ok, _row} = Domains.set_profile_domain(:owner, {:antigravity, "default"}, :work)

    test = self()

    Ontic.TestEnv.put(ImageGen,
      runner: fn backend, request ->
        send(test, {:ran, backend, request})
        {:ok, @png}
      end
    )

    cwd = Ontic.TestTmp.dir!("media-cwd")
    session = session!(seeded.pm, %{cwd: cwd, domain: :personal})
    %{ctx: Tools.Context.for_session(session), cwd: cwd, session: session}
  end

  defp listed?(ctx), do: Enum.any?(Tools.list(ctx), &(&1["name"] == "media_generate_image"))

  @tag spec: "ontic.tools.generate_image"
  test "makes the image on the resolved backend, keeps it in the thread and shows it once",
       %{ctx: ctx, session: session} do
    assert Tools.grants?(["thread.*"], "media.generate_image")
    refute Tools.grants?(["bw.*"], "media.generate_image")
    assert listed?(ctx)
    prompt = String.duplicate("A red fox in snow. ", 250) <> "At sunset."

    assert {:ok, result} =
             Tools.call(ctx, "media_generate_image", %{
               "prompt" => prompt,
               "aspect_ratio" => "16:9",
               "transparent_background" => true,
               "caption" => "The fox"
             })

    assert_received {:ran, %{harness: :codex, profile: "home"},
                     %{prompt: ^prompt, aspect_ratio: "16:9", references: []} = request}

    assert request.transparent_background
    assert result.caption == "The fox"
    assert result.shown =~ "Do not describe"
    assert {:ok, @png, "image/png"} = Attachments.read(result.image.id, true)
    assert Attachments.in_scope?(result.image, Attachments.scope(session))
    assert File.read!(result.path) == @png

    assert %{images: [%{id: id}], caption: "The fox"} =
             Attachments.shown_image("media.generate_image", Jason.encode!(result))

    assert id == result.image.id

    assert {:ok, quiet} =
             Tools.call(ctx, "media_generate_image", %{"prompt" => "x", "show" => false})

    refute Map.has_key?(quiet, :image)
    assert Attachments.shown_image("media.generate_image", Jason.encode!(quiet)) == %{}
  end

  @tag spec: "ontic.tools.generate_image"
  test "reference images enforce secret rules, and generation is unavailable when off or lacking a domain backend",
       %{ctx: ctx, cwd: cwd} do
    File.write!(Path.join(cwd, "sketch.png"), @png)
    File.write!(Path.join(cwd, ".env"), "API_KEY=not-a-real-key\n")

    assert {:error, error} =
             Tools.call(ctx, "media_generate_image", %{
               "prompt" => "Make it blue",
               "reference_images" => ["sketch.png", ".env"]
             })

    assert error =~ "can hold secrets"
    refute_received {:ran, _backend, _request}

    assert {:ok, _result} =
             Tools.call(ctx, "media_generate_image", %{
               "prompt" => "Make it blue",
               "reference_images" => ["sketch.png"]
             })

    assert_received {:ran, _backend, %{references: [reference]}}
    assert File.read!(reference) == @png

    # A personal thread with only work profiles has no backend.
    {:ok, _row} = Domains.set_profile_domain(:owner, {:codex, "home"}, :work)
    refute listed?(ctx)

    # With image generation off, the tool is unlisted and calls are refused.
    :ok = ImageGen.save_picks(personal: :off)
    refute listed?(ctx)
    refute Tools.Media.available?("media.generate_image", ctx)

    assert {:error, "Image generation is off" <> _} =
             Tools.call(ctx, "media_generate_image", %{"prompt" => "A fox"})

    refute_received {:ran, _backend, _request}
  end
end
