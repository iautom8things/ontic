defmodule OnticWeb.UploadWriterTest do
  use ExUnit.Case, async: true

  @moduletag :web_threads

  alias OnticWeb.UploadWriter

  @tag spec: "ontic.web.threads.req.file_attachments"
  test "hashes an upload as it writes it, and reports a write that fails" do
    {:ok, state} = UploadWriter.init([])
    {:ok, state} = UploadWriter.write_chunk("one ", state)
    {:ok, state} = UploadWriter.write_chunk("two", state)
    {:ok, state} = UploadWriter.close(state, :done)

    assert %{path: path, sha256: sha256} = UploadWriter.meta(state)
    assert File.read!(path) == "one two"
    assert sha256 == Base.encode16(:crypto.hash(:sha256, "one two"), case: :lower)

    assert {:error, _reason, ^state} = UploadWriter.write_chunk("three", state)
  end
end
