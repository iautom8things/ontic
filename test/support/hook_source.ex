defmodule OnticWeb.HookSource do
  @moduledoc """
  A colocated hook's JavaScript as its module's source holds it, for tests
  that hold a hook to what it may and may not do in the browser.
  """

  @doc "The body of the `<script>` that defines hook `name` (`.ThreadScroll`) in `path`."
  @spec read!(Path.t(), String.t()) :: String.t()
  def read!(path, name) do
    source = File.read!(Path.expand(path, File.cwd!()))
    tag = ~s(<script :type={Phoenix.LiveView.ColocatedHook} name="#{name}">)
    [_, rest] = String.split(source, tag, parts: 2)
    [body, _] = String.split(rest, "</script>", parts: 2)
    body
  end
end
