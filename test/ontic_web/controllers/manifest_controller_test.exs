defmodule OnticWeb.ManifestControllerTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  alias Ontic.Look.Token

  @tag spec: "ontic.web.shell.req.home_screen_manifest"
  test "the manifest opens standalone on the night canvas and lists each icon at its real size",
       %{conn: conn} do
    conn = get(conn, ~p"/manifest.webmanifest")

    assert [type] = get_resp_header(conn, "content-type")
    assert type =~ "application/manifest+json"

    manifest = conn |> response(200) |> Jason.decode!()

    assert %{"id" => "/", "name" => "Ontic", "start_url" => "/", "scope" => "/"} = manifest
    assert manifest["display"] == "standalone"

    # The night canvas of the look in the store, never the day's white.
    night = Ontic.Repo.get!(Token, "canvas").dark
    assert manifest["background_color"] == night
    assert manifest["theme_color"] == night
    refute night == "#FFFFFF"

    sizes =
      for %{"src" => src, "sizes" => declared} <- manifest["icons"] do
        png = File.read!(Path.join([:code.priv_dir(:ontic), "static", src]))
        <<0x89, "PNG", _::binary-size(12), width::32, height::32, _::binary>> = png
        assert declared == "#{width}x#{height}"
        width
      end

    assert 192 in sizes and 512 in sizes
    assert Enum.any?(manifest["icons"], &(&1["purpose"] == "any maskable"))
  end
end
