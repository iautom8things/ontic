defmodule Ontic.Turns.WaitsTest do
  # Which replies say that something waits on the owner, and which only look like it.
  use ExUnit.Case, async: true

  @moduletag :attention

  alias Ontic.Turns.Waits

  defp says(reply, named? \\ false) do
    with %{says: says} <- Waits.find(reply, "Robin Oak", named?), do: says
  end

  @tag spec: "ontic.attention.left_waiting"
  test "strong words are found, with the sentence as the reply has it" do
    for reply <- [
          "The pull request waits for your review.",
          "This is blocked on you.",
          "I am waiting on Robin.",
          "Two things are still pending on Robin Oak.",
          "The release needs your go-ahead.",
          "It needs Robin's final yes.",
          "I'm stuck on your decision about `harbor`.",
          "**Waiting on you:** the sign-in on pine."
        ] do
      assert says("All green.\n\nDone here. #{reply} Then I go on."), reply
    end

    assert says("Done. The `pine` release waits on [you](/chat/1). More.") ==
             "The pine release waits on you."
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a list under the sentence comes along" do
    reply = """
    The move is ready.

    Waiting on you whenever you are ready:

    1. **Sign in** on pine
    2. Pick a name for the harbor
    3. Say yes to the new price

    That is all.
    """

    assert Waits.find(reply, "Robin", false) == %{
             says: "Waiting on you whenever you are ready:",
             more: "Sign in on pine\nPick a name for the harbor\nSay yes to the new price"
           }

    assert %{says: "Waiting on you", more: "A look at the page"} =
             Waits.find("## Waiting on you\n- A look at the page", "Robin", false)
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a denial, a condition, the past, a quote and the name of the list are none" do
    for reply <- [
          "Nothing waits on you.",
          "Not waiting for you: the tests run by themselves.",
          "Nothing is open, blocked or waiting on you.",
          "The job isn't blocked on you.",
          "If the run fails, it waits for your answer.",
          "It was waiting on you until noon.",
          "It now stands under Waiting on you.",
          "The note said \"waiting on you\" and is gone.",
          "The button reads `Waiting on you`.",
          "> Waiting on you: the sign-in",
          "| State | waits on you |",
          "```\nwaiting on you\n```",
          "I am waiting for your message queue to drain.",
          "I wait for you to finish.",
          "What do you think of the new color?"
        ] do
      refute says(reply), reply
    end
  end

  @tag spec: "ontic.attention.left_waiting"
  test "a worker's you is whoever started it, so only the name counts" do
    refute says("The pull request waits for your review.", true)
    assert says("The pull request waits for Robin.", true)
    assert says("Deleting it needs Robin’s decision.", true)
  end
end
