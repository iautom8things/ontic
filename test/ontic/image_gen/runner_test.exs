defmodule Ontic.ImageGen.RunnerTest do
  # The runner's argv per harness, its prompt, and how it finds the image a
  # run made: a file in its folder first, else a fresh file under the
  # profile's home its output names, else Codex's inline result. No CLI
  # starts.
  use ExUnit.Case, async: true

  @moduletag :tools

  alias Ontic.ImageGen.Runner

  @request %{
    prompt: "A red fox",
    references: ["/r/sketch.png"],
    aspect_ratio: "16:9",
    transparent_background: true
  }

  @tag spec: "ontic.tools.generate_image"
  test "each harness runs its own image tool headless, single-turn, with no MCP server" do
    codex = Runner.argv(%{harness: :codex, profile: "home", model: nil}, @request)
    assert ["exec", "--ephemeral", "--ignore-user-config" | _] = codex
    assert "mcp_servers={}" in codex and "features.image_generation=true" in codex
    assert "features.apps=false" in codex
    assert ["-i", "/r/sketch.png", "-"] = Enum.take(codex, -3)

    grok = Runner.argv(%{harness: :grok, profile: "home", model: "grok-imagine"}, @request)
    assert ["--tools", "image_gen,image_edit" | _] = Enum.drop_while(grok, &(&1 != "--tools"))
    assert ["--deny", "MCPTool(*)" | _] = Enum.drop_while(grok, &(&1 != "--deny"))
    assert ["--model", "grok-imagine", "-p", prompt] = Enum.take(grok, -4)
    assert prompt =~ "Aspect ratio 16:9. Use a transparent background."
    assert prompt =~ "Start from these images: /r/sketch.png."
    assert String.ends_with?(prompt, "The image: A red fox")
  end

  @tag spec: "ontic.tools.generate_image"
  test "reads a fresh file in the run folder or profile home, and never reads outside, old, or symlinked paths" do
    dir = Ontic.TestTmp.dir!("runner-none")
    home = Ontic.TestTmp.dir!("runner-home")
    elsewhere = Ontic.TestTmp.dir!("runner-elsewhere")
    run = %{home: home, since: System.os_time(:second)}

    # An image outside the profile's home, as an echoed prompt names it.
    outside = Path.join(elsewhere, "private.png")
    File.write!(outside, "private")

    # An image under the home from before the run.
    old = Path.join([home, "images", "old.png"])
    File.mkdir_p!(Path.dirname(old))
    File.write!(old, "old")
    File.touch!(old, run.since - 60)

    # A link in the run's folder to a file elsewhere.
    File.ln_s!(outside, Path.join(dir, "link.png"))

    assert {:error, "it finished without saving an image"} =
             Runner.found(dir, "Draw like #{outside}\nsaved #{old}", run)

    found_dir = Ontic.TestTmp.dir!("runner-found")
    saved = Path.join([home, "generated_images", "ig_1.png"])
    File.mkdir_p!(Path.dirname(saved))
    File.write!(saved, "made")

    stdout = ~s({"item":{"type":"image_generation","savedPath":"#{saved}"}})
    assert {:ok, "made"} = Runner.found(found_dir, stdout, run)

    here = Path.join(found_dir, "fox.webp")
    File.write!(here, "here")
    assert {:ok, "here"} = Runner.found(found_dir, stdout, run)
  end

  @tag spec: "ontic.tools.generate_image"
  test "finds the image that Codex kept for its own thread without copying or naming it" do
    dir = Ontic.TestTmp.dir!("runner-kept")
    home = Ontic.TestTmp.dir!("runner-kept-home")
    run = %{home: home, since: System.os_time(:second)}
    [mine, other] = for _ <- 1..2, do: Ecto.UUID.generate()

    for {id, text} <- [{mine, "mine"}, {other, "another run's"}] do
      folder = Path.join([home, "generated_images", id])
      File.mkdir_p!(folder)
      File.write!(Path.join(folder, "exec-1.png"), text)
    end

    stdout =
      Enum.join(
        [
          ~s({"type":"thread.started","thread_id":"#{mine}"}),
          ~s({"type":"item.completed","item":{"id":"item_3","type":"tool_call","tool":"image_generation"}})
        ],
        "\n"
      )

    assert {:ok, "mine"} = Runner.found(dir, stdout, run)

    # Neither one from before the run, nor a thread that has none.
    File.touch!(Path.join([home, "generated_images", mine, "exec-1.png"]), run.since - 60)
    assert {:error, _none} = Runner.found(dir, stdout, run)

    assert {:error, _none} =
             Runner.found(dir, String.replace(stdout, mine, Ecto.UUID.generate()), run)
  end
end
