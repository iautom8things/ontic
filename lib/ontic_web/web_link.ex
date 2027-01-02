defmodule OnticWeb.WebLink do
  @moduledoc """
  Which stored addresses a page may draw as a link. An agent or a linked machine can store any text
  as the address of an artifact or a source, and `<.link>` raises on a scheme it does not know.
  """

  @doc "`url` when it is a full http or https address, else nil. What is no link shows as text."
  @spec url(term()) :: String.t() | nil
  def url("" <> url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: "" <> host}}
      when scheme in ["http", "https"] and host != "" ->
        url

      _other ->
        nil
    end
  end

  def url(_none), do: nil
end
