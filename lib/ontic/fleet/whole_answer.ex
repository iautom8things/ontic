defmodule Ontic.Fleet.WholeAnswer do
  @moduledoc """
  The most that Ontic reads of an answer of a linked machine which it holds in memory as a whole
  (ontic.platform.peer_answers). A file goes to the disk as it arrives and a live stream has no
  end, so a request with an `:into` of its own is left alone.

  The limit counts while the answer arrives, and again while it is unpacked. One that is longer
  reads as a refusal with the limit in its words, which every client of a peer shows.
  """

  alias Ontic.Fleet.Unpack

  # A page of a thread is a few megabytes and the largest widget is 8 MiB.
  @most 64 * 1024 * 1024

  @doc "The most bytes of one answer, packed or not."
  @spec most() :: pos_integer()
  def most, do: @most

  @doc "That the machine `name` sent more than `most` bytes."
  @spec words(String.t(), pos_integer()) :: String.t()
  def words(name, most \\ @most),
    do: "#{name} sent more than the #{div(most, 1024 * 1024)} MiB that Ontic reads in one answer."

  @doc "Whether `response` stands for an answer that was too long, so the request did arrive."
  @spec too_long?(Req.Response.t()) :: boolean()
  def too_long?(response), do: Req.Response.get_private(response, :ontic_too_long) != nil

  @doc "Limits what `req` answers as a whole, from the machine `name`."
  @spec limit(Req.Request.t(), String.t(), pos_integer()) :: Req.Request.t()
  def limit(req, name, most \\ @most) do
    req
    |> Req.Request.append_request_steps(ontic_whole: &collect(&1, name, most))
    |> Req.Request.append_response_steps(ontic_whole: &unpack(&1, name, most))
  end

  defp collect(%{into: nil} = req, name, most) do
    into = fn {:data, data}, {req, response} ->
      body = response.body <> data

      if byte_size(body) > most,
        do: {:halt, {req, too_long(response, name, most)}},
        else: {:cont, {req, %{response | body: body}}}
    end

    Req.Request.put_private(%{req | into: into}, :ontic_whole, true)
  end

  defp collect(req, _name, _most), do: req

  # Req itself unpacks only what it collected, and without a limit.
  defp unpack({%{private: %{ontic_whole: true}} = req, %{body: body} = response}, name, most)
       when body != "" do
    if req.options[:raw] do
      {req, response}
    else
      case Req.Response.get_header(response, "content-encoding") do
        ["gzip"] -> {req, unpacked(Unpack.gzip(body, most), :gzip, response, name, most)}
        ["zstd"] -> {req, unpacked(Unpack.zstd(body, most), :zstd, response, name, most)}
        _plain -> {req, response}
      end
    end
  end

  defp unpack(answer, _name, _most), do: answer

  defp unpacked({:ok, body}, _format, response, _name, _most),
    do: %{plain(response) | body: body}

  defp unpacked(:too_large, _format, response, name, most), do: too_long(response, name, most)

  defp unpacked(:damaged, format, response, _name, _most),
    do: %Req.DecompressError{format: format, data: response.body}

  defp too_long(response, name, most) do
    words = words(name, most)

    %{plain(response) | status: 422, body: Jason.encode!(%{error: words})}
    |> Req.Response.put_header("content-type", "application/json")
    |> Req.Response.put_private(:ontic_too_long, words)
  end

  defp plain(response) do
    response
    |> Req.Response.delete_header("content-encoding")
    |> Req.Response.delete_header("content-length")
  end
end
