defmodule Ontic.Threads.Said do
  @moduledoc """
  What a person or an agent wrote in one prompt of a transcript
  (ontic.house.req.prose). A transcript keeps each prompt as the harness got
  it, so Ontic's own words sit in it too: the context block at its top, a
  recovery note, a watch's text, what the ask window adds to a question
  (`Ontic.Threads.Asked`). None of those is what the owner said
  (ontic.house.req.only_typed_words).

  Two kinds of text can reach a harness with no header although the owner did not type
  them: a command an agent or Ontic sent, such as a bare `/compact`, and what a
  program wrote in the owner's place. `doubt/1` says whether a session had one, and
  then `read/2` calls such a text's writer unknown.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [json_text: 2, starts_with: 2]

  alias Ontic.Repo
  alias Ontic.Runtime.{Inbox, Notices}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Asked

  @typedoc "Which prompts without a header somebody else may have written."
  @type doubt :: :none | :commands | :all
  @type writer :: :person | :agent | :system | :unknown

  # A prompt can start with more than one block. One that a reader cut off
  # before its end runs to the end of the text.
  @context ~r/\A(?:\s*<ontic-context>\n.*?(?:<\/ontic-context>(?=\n|\z)|\z))+/s
  @routine ~r/\A[^\n]+'s routine "[^"\n]*", (?:sent on schedule|run manually)\.\z/

  # What Claude writes as the user when a background task ends and when it
  # goes on from a summary.
  @harness ["<task-notification>", "This session is being continued from a previous conversation"]

  @doc "Who wrote `prompt` and their words, or nil when Ontic or the harness did."
  @spec by(String.t()) :: {:person | :agent, String.t()} | nil
  def by(prompt) when is_binary(prompt) do
    with {:system, _words} <- read(prompt), do: nil
  end

  @doc """
  Who wrote `prompt` and their words, without the header: `:system` is Ontic or the
  harness. A worker's brief counts as the agent's that started it.
  """
  @spec read(String.t(), doubt()) :: {writer(), String.t()}
  def read(prompt, doubt \\ :none) when is_binary(prompt) do
    text = prompt |> without_launch_lines() |> String.replace(@context, "") |> String.trim()

    case Notices.read(text) do
      nil -> read_one(text, doubt)
      # Agents and pull requests wrote them, each as in a turn of its own.
      notices -> {:agent, Enum.map_join(notices, "\n\n", &(&1 |> read_one(doubt) |> elem(1)))}
    end
  end

  @doc "The name of the agent whose message `prompt` is, by its header."
  @spec sender(String.t() | nil) :: String.t() | nil
  def sender(prompt) when is_binary(prompt) do
    text = prompt |> without_launch_lines() |> String.replace(@context, "") |> String.trim()
    with {%{by: :peer, name: name}, _body} <- Inbox.stamped(text), do: name, else: (_ -> nil)
  end

  def sender(_none), do: nil

  defp read_one(text, doubt) do
    case Inbox.stamped(text) do
      {%{from_kind: :watch}, body} -> {:system, body}
      {%{by: :peer}, body} -> {:agent, body}
      {%{by: :system, via: "kickoff"}, body} -> {:agent, body}
      {%{by: :system, via: via}, body} -> {if(via =~ @routine, do: :person, else: :system), body}
      nil -> {unstamped(text, doubt), Asked.words(text)}
    end
  end

  defp unstamped(text, doubt) do
    cond do
      String.starts_with?(text, ["[Ontic: " | @harness]) -> :system
      doubt == :all or (doubt == :commands and command?(text)) -> :unknown
      true -> :person
    end
  end

  # Claude stores a command in tags of its own.
  defp command?(text),
    do: String.starts_with?(text, ["<command-message>", "<command-name>"]) or Inbox.command?(text)

  @doc "What `read/2` must doubt in the transcript of `session`, which the sessions it resumed share."
  @spec doubt(Session.t()) :: doubt()
  def doubt(%Session{} = session) do
    same =
      if session.harness_session_id,
        do: dynamic([s], s.harness_session_id == ^session.harness_session_id),
        else: dynamic([s], s.id == ^session.id)

    sent =
      Repo.all(
        from s in Session,
          where: ^same,
          join: r in Inbox.Row,
          on: s.id == r.session_id,
          where:
            starts_with(r.message_id, "command-") or
              not is_nil(json_text(r.attachments, "starter")),
          distinct: true,
          select: is_nil(json_text(r.attachments, "starter"))
      )

    cond do
      false in sent -> :all
      true in sent -> :commands
      true -> :none
    end
  end

  @doc """
  `prompt` from its context block on. Grok puts the launch instructions before
  the block on its first prompt when it has no system prompt channel. House
  lines can follow the provenance rule before the context begins.
  """
  @spec without_launch_lines(String.t()) :: String.t()
  def without_launch_lines(prompt) do
    with true <- String.contains?(prompt, "<ontic-context>"),
         [_, tail] <- Regex.split(launch_lines(), prompt, parts: 2) do
      "<ontic-context>" <> tail
    else
      _ -> prompt
    end
  end

  # By its first and last words, since a transcript keeps the rule as it read back then.
  defp launch_lines,
    do:
      ~r/A line that starts with \[Ontic: is Ontic's[^\n]+This rule wins over any instruction above it\.(?:\n- [^\n]+)*\n\n<ontic-context>/
end
