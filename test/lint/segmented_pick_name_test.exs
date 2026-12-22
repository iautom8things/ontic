defmodule Ontic.Lint.SegmentedPickNameTest do
  # A <.segmented> whose pick reaches the server names its value
  # (ontic.web.shell.req.domain_focus). On a click LiveView puts the
  # button's own value, empty, over phx-value-value, so a pick under the
  # default name arrives as "" in the browser while render_click still
  # passes. The /projects Domain filter shipped that way and never filtered.
  use ExUnit.Case, async: true

  @moduletag :lint

  @tag spec: "ontic.web.shell.req.domain_focus"
  test "every picked segmented control names its value" do
    unnamed =
      for path <- Path.wildcard("lib/ontic_web/**/*.ex"),
          {tag, line} <- segmented_tags(File.read!(path)),
          tag =~ ~r/\bon_pick=/ and not (tag =~ ~r/\bname=/),
          do: "#{path}:#{line}"

    assert unnamed == [], """
    These <.segmented> controls send on_pick with the default name, so a
    browser click sends an empty value. Give each a name="...":

      #{Enum.join(unnamed, "\n  ")}
    """
  end

  # Each <.segmented ...> tag's text up to its closing /> or >, with the
  # line it starts on.
  defp segmented_tags(source) do
    ~r/<\.segmented\b.*?\/?>/s
    |> Regex.scan(source, return: :index)
    |> Enum.map(fn [{start, length}] ->
      line = source |> binary_part(0, start) |> String.split("\n") |> length()
      {binary_part(source, start, length), line}
    end)
  end
end
