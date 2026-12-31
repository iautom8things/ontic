defmodule Ontic.Tools.Messages do
  @moduledoc """
  Send an Ontic agent a message or reply to the agent who started this
  turn, here or on another of the owner's machines (ontic.tools.remote_messages).
  """

  @behaviour Ontic.Tools
  import Ontic.Tools.Schema
  alias Ontic.Messages

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "messages.send",
        "Send another agent a message: by agent name, session id, bw ticket, thread id or an open thread's exact title. A project's slug reaches its PM (lead). Call status.threads to find a thread and its handle. It wakes an idle session, waits behind a running turn, and resumes an ended one. A message that starts with a /command runs as that command. For an agent on another of #{Ontic.Identity.display_name()}'s machines, put the machine first: laptop/project-pm. For what a machine itself does, write to its Operator, whose to status.instances gives: laptop/operator. The message waits up to 24 hours for that machine; a bare name always means this machine.",
        %{
          "to" =>
            str(
              "Agent name, project slug for its PM, session id, bw ticket, thread id or thread title, or <machine>/<one of those>. There only a PM goes by its title."
            ),
          "text" =>
            str(
              "Your message. To another machine, one over 64 KiB goes as a file: the recipient reads how it begins and where the whole text lies. Such a long text runs no /command, and one from a personal chat does not go to a work machine."
            ),
          "files" =>
            strs(
              "Paths of files that go with it, 32 MB together at most. The recipient gets the path of a copy, also on another machine."
            )
        },
        ["to", "text"]
      ),
      tool(
        "messages.reply",
        "Answer the agent whose message you read in this turn, on this machine or the one it wrote from. When several agents wrote, name one in to, or the last one gets it.",
        %{
          "text" => str("Your reply."),
          "to" =>
            str(
              "Only when several agents wrote in this turn: the session id in the header of the message you answer, with its machine when it names one."
            ),
          "files" => strs("Paths of files that go with it, as in messages.send.")
        },
        ["text"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("messages.send", args, caller),
    do:
      Messages.send(
        caller,
        args["to"],
        args["text"],
        "messages.send",
        strings(args, "files") || []
      )

  def call("messages.reply", args, caller),
    do:
      Messages.reply(
        caller,
        args["text"],
        optional(args, "to"),
        strings(args, "files") || []
      )
end
