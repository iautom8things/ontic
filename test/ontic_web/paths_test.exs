defmodule OnticWeb.PathsTest do
  use ExUnit.Case, async: true
  use OnticWeb, :html

  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  @moduletag :web_platform

  defp page(assigns) do
    ~H"""
    <.link navigate={~p"/settings"}>Settings</.link>
    <img src={~p"/images/logo.svg"} alt="" />
    """
  end

  test "each path of a page starts with the prefix of its process, and of no other" do
    assert rendered_to_string(page(%{})) =~ ~s(href="/settings")

    under =
      Task.await(
        Task.async(fn ->
          OnticWeb.Paths.put_prefix("/peer-ui/annex")
          rendered_to_string(page(%{}))
        end)
      )

    assert under =~ ~s(href="/peer-ui/annex/settings")
    assert under =~ ~s(src="/peer-ui/annex/images/logo.svg")
    assert rendered_to_string(page(%{})) =~ ~s(href="/settings")
  end

  test "only a page under a prefix tells the browser about one" do
    root = fn -> rendered_to_string(Layouts.root(%{inner_content: ""})) end
    refute root.() =~ ~s(name="prefix")

    OnticWeb.Paths.put_prefix("/peer-ui/annex")
    page = root.()
    assert page =~ ~s(name="prefix" content="/peer-ui/annex")
    assert page =~ ~r|src="/peer-ui/annex/assets/js/app[^"]*\.js|
  end
end
