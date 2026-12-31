defmodule OnticWeb.LinkedPlaceTest do
  use ExUnit.Case, async: true

  @moduletag :web_threads
  @moduletag spec: "ontic.attention.question_shows"

  import Phoenix.LiveViewTest

  alias Ontic.Holds.About
  alias OnticWeb.LinkedPlace

  test "the place has the proportions of the picture, and says what is the case" do
    html = render_component(&LinkedPlace.place/1, id: "p", name: "annex", width: 640, height: 320)
    assert html =~ "--w: 640px; --ratio: 2.0"
    assert html =~ "Loading from annex"

    updating = render_component(&LinkedPlace.place/1, id: "p", name: "annex", state: :updating)
    assert updating =~ "annex is updating. This shows as soon as it is back."
    refute updating =~ "--ratio"
  end

  test "a picture that only a hash names is called by its place" do
    image = &%{"kind" => "image", "id" => &1, "name" => &1}
    hash = String.duplicate("da2fabd1", 8) <> ".png"

    [first, page, second] =
      items = [image.(hash), %{"kind" => "html", "name" => "a"}, image.("home.png")]

    assert About.label(first, items) == "Picture 1 of 2"
    assert About.label(first, [first]) == "Picture"
    assert About.label(second, items) == "home.png"
    assert About.label(page, items) == "a"
    assert About.label(image.("da2fabd120fc…"), [page]) == "Picture"
  end
end
