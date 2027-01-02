defmodule Ontic.Fleet.WholeAnswerTest do
  # What Ontic reads of a linked machine's answer as a whole (ontic.platform.peer_answers).
  use ExUnit.Case, async: true

  alias Ontic.Fleet.{Answer, Unpack, WholeAnswer}

  @moduletag :projects
  @moduletag spec: "ontic.platform.peer_answers"
  @most 1024 * 1024
  @words "annex sent more than the 1 MiB that Ontic reads in one answer."

  defp ask(body, headers \\ [], opts \\ []) do
    plug = fn conn ->
      conn |> Plug.Conn.merge_resp_headers(headers) |> Plug.Conn.send_resp(200, body)
    end

    [plug: plug, retry: false, decode_body: false, compressed: true, url: "http://annex"]
    |> Req.new()
    |> WholeAnswer.limit("annex", @most)
    |> Answer.to("annex")
    |> Req.get(opts)
  end

  defp zstd(bytes), do: bytes |> :zstd.compress() |> IO.iodata_to_binary()
  defp zeros(bytes), do: :binary.copy(<<0>>, bytes)

  test "an answer up to the limit arrives whole, packed or not" do
    for body <- [~s({"a":1}), String.duplicate("line ", 1_000), zeros(@most)] do
      assert {:ok, %{status: 200, body: ^body}} = ask(body)

      for {name, packed} <- [{"gzip", :zlib.gzip(body)}, {"zstd", zstd(body)}] do
        assert {:ok, %{status: 200, body: ^body} = response} =
                 ask(packed, [{"content-encoding", name}])

        assert Req.Response.get_header(response, "content-encoding") == []
      end
    end
  end

  test "a longer one is a refusal that names the limit, also when only its content is longer" do
    long = zeros(@most + 1)

    for {body, headers} <- [
          {long, []},
          {:zlib.gzip(long), [{"content-encoding", "gzip"}]},
          {zstd(long), [{"content-encoding", "zstd"}]}
        ] do
      assert {:ok, %{status: 422} = response} = ask(body, headers)
      assert Jason.decode!(response.body) == %{"error" => @words}
      assert Answer.words(response) == @words
    end
  end

  test "a page that goes on as it came stays packed, and a request with a place of its own has no limit" do
    packed = :zlib.gzip("page")
    headers = [{"content-encoding", "gzip"}]
    assert {:ok, %{body: ^packed}} = ask(packed, headers, raw: true)

    long = zeros(@most + 1)
    assert {:ok, %{status: 200, body: [^long]}} = ask(long, [], into: [])
  end

  test "a damaged one is no answer" do
    gzip = :zlib.gzip("page")

    for {name, damaged} <- [
          {"gzip", "no such thing"},
          {"gzip", binary_part(gzip, 0, byte_size(gzip) - 3)},
          {"zstd", "no such thing"}
        ] do
      assert {:error, %Req.DecompressError{}} = ask(damaged, [{"content-encoding", name}])
    end
  end

  test "unpacking takes several packed parts in a row" do
    assert Unpack.gzip(:zlib.gzip("ab") <> :zlib.gzip("cd"), 4) == {:ok, "abcd"}
    assert Unpack.zstd(zstd("ab") <> zstd("cd"), 4) == {:ok, "abcd"}
    assert Unpack.zstd(zstd("ab") <> zstd("cd"), 3) == :too_large
  end
end
