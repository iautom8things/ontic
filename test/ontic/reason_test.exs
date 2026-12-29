defmodule Ontic.ReasonTest do
  use ExUnit.Case, async: true

  @moduletag :ops

  import ExUnit.CaptureLog

  alias Ontic.Reason

  test "a machine that does not answer is off or away, and the log has the raw reason" do
    log =
      capture_log(fn ->
        assert Reason.unreachable("annex", %Req.TransportError{reason: :econnrefused}) ==
                 "Ontic could not reach annex. It is off or away."

        assert Reason.unreachable("annex", %Req.TransportError{reason: :timeout}) ==
                 "Ontic could not reach annex. It did not answer in time."

        for reason <- [:closed, {:tls_alert, {:unknown_ca, ~c"no"}}] do
          assert Reason.unreachable("annex", %Req.TransportError{reason: reason}) ==
                   "Ontic could not reach annex. The connection failed."
        end
      end)

    assert log =~ "Reaching annex failed: Req.TransportError :econnrefused"
  end

  test "a reason becomes a sentence, and text stays as it is" do
    capture_log(fn ->
      assert Reason.words({:refused, "Its folder is gone"}, "x") == "Its folder is gone."
      assert Reason.words("Ready?", "x") == "Ready?"
      assert Reason.words(:enoent, "x") == "No such file or directory."
      assert Reason.words({:timeout, {GenServer, :call, []}}, "x") == "It took too long."
      assert Reason.words({:badmatch, %{a: 1}}, "x") == "Ontic's log has the details."
    end)
  end

  test "a changeset says its first error" do
    changeset =
      {%{}, %{repo_name: :string}}
      |> Ecto.Changeset.cast(%{repo_name: "abcd"}, [:repo_name])
      |> Ecto.Changeset.validate_length(:repo_name, max: 3)

    capture_log(fn ->
      assert Reason.words(changeset, "x") == "Repo name should be at most 3 character(s)."
    end)
  end

  test "the log never gets the arguments of a launch that raised" do
    stack = [{Ontic.Runtime, :launch, ["bearer-7"], []}]

    log =
      capture_log(fn ->
        Reason.words({%RuntimeError{message: "bearer-7"}, stack}, "The start")
        Reason.words({:launch, %{held: "bearer-7"}, "bearer-7"}, "The start")
      end)

    assert log =~ "RuntimeError in Ontic.Runtime.launch"
    refute log =~ "bearer-7"
  end
end
