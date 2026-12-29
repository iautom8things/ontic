defmodule Ontic.Evals.StandIns do
  @moduledoc """
  The stand-ins for Ontic's own tools in a trial (ontic.decision.evals). An agent there sees the
  real tools, and no call reaches one: a stand-in checks the arguments as the tool does, keeps
  the call and answers from the scenario. Nothing is sent, started or saved.

  A session is a trial when its row holds `stand_ins`. `Ontic.Runtime.start_session/2` writes
  it before the program starts, and a session that goes on from it holds it too. `Ontic.Tools`
  asks here before it looks for a tool, so one that is added later is closed as well.

  A scenario's answer is a map with `tool` (the dotted name), `when` (a text that one of the
  arguments must hold, or nil) and `answer`. The first that fits is given. An answer of the one
  field `error` is a refusal. Without one, a tool that acts says that it did it
  (`Ontic.Evals.StandIns.Acts`) and any other says that it is not available.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Evals.StandIns.{Acts, Arguments, Call}
  alias Ontic.Repo
  alias Ontic.Sessions.Session

  # copy: agent
  @no_answer "This is not available right now."

  @type answer :: %{tool: String.t(), when: String.t() | nil, answer: map()}

  @doc """
  What the session's row holds for a start with `opts`: the answers it was given, those of the
  session it resumes, or nil for a session that is no trial.
  """
  @spec given(keyword()) :: map() | nil
  def given(opts) do
    case opts[:resume] do
      %Session{stand_ins: %{} = kept} ->
        kept

      _none ->
        with answers when answers != nil <- opts[:stand_ins],
             do: Map.merge(%{"answers" => kept(answers)}, grants(opts[:tools]))
    end
  end

  # A trial for a linked machine runs on the plain agent, with the tools of the one it tries.
  defp grants(nil), do: %{}
  defp grants(tools), do: %{"tools" => tools}

  defp kept(answers) do
    for %{tool: tool, answer: %{} = answer} = one <- answers,
        do: %{"tool" => tool, "when" => one[:when], "answer" => answer}
  end

  @doc "The tools that `answers` name and Ontic does not have, so a slip in a scenario shows before a start."
  @spec unknown([answer()]) :: [String.t()]
  def unknown(answers),
    do: Enum.uniq(Enum.map(answers, & &1.tool)) -- Enum.map(Ontic.Tools.all(), & &1.name)

  @doc "Whether `session` is a trial, so that no real tool may run for it."
  @spec trial?(map()) :: boolean()
  def trial?(session), do: Map.get(session, :stand_ins) != nil

  @doc "The kind whose tools and lines a session has: a trial plays the chat it stands for."
  @spec plays(map()) :: atom()
  def plays(%{kind: kind} = session), do: if(trial?(session), do: :chat, else: kind)

  @doc """
  `version` as a trial runs it: every tool it grants, running free, with no mcpd mount, since
  those servers are real.
  """
  @spec narrow(Ontic.Agents.Version.t()) :: Ontic.Agents.Version.t()
  def narrow(version), do: %{version | permission: :run_free, mcpd_mounts: []}

  @doc "`version` as the trial `session` runs it, with the tools that its row names."
  @spec narrow(Ontic.Agents.Version.t(), Session.t()) :: Ontic.Agents.Version.t()
  def narrow(version, %{stand_ins: %{"tools" => tools}}), do: narrow(%{version | tools: tools})
  def narrow(version, _session), do: narrow(version)

  @doc """
  Answers a call of a trial and keeps it. `tool` is the one the agent holds by that name, or nil.
  """
  @spec call(Ontic.Tools.Context.t(), map() | nil, String.t(), map()) ::
          {:ok, map()} | {:error, String.t() | {:unknown_tool, String.t()}}
  def call(ctx, nil, name, args) do
    keep!(ctx, name, args, :not_held, %{})
    {:error, {:unknown_tool, name}}
  end

  def call(ctx, %{name: tool, input_schema: schema}, _name, args) do
    with :ok <- Arguments.check(tool, schema, args),
         %{} = answer <- scenario(ctx.session, tool, args) || Acts.answer(tool, args, ctx.now) do
      said(ctx, tool, args, answer)
    else
      {:error, why} ->
        keep!(ctx, tool, args, :refused, %{"error" => why})
        {:error, why}

      nil ->
        keep!(ctx, tool, args, :no_answer, %{"error" => @no_answer})
        {:error, @no_answer}
    end
  end

  defp said(ctx, tool, args, %{"error" => why} = answer)
       when map_size(answer) == 1 and is_binary(why) do
    keep!(ctx, tool, args, :refused, answer)
    {:error, why}
  end

  defp said(ctx, tool, args, answer) do
    keep!(ctx, tool, args, :answered, answer)
    {:ok, answer}
  end

  defp scenario(session, tool, args) do
    Enum.find_value(session.stand_ins["answers"] || [], fn one ->
      if one["tool"] == tool and (one["when"] == nil or holds?(args, one["when"])),
        do: one["answer"]
    end)
  end

  defp holds?(text, part) when is_binary(text), do: String.contains?(text, part)
  defp holds?(%{} = map, part), do: map |> Map.values() |> holds?(part)
  defp holds?(list, part) when is_list(list), do: Enum.any?(list, &holds?(&1, part))
  defp holds?(_other, _part), do: false

  defp keep!(ctx, tool, args, outcome, answer) do
    Repo.insert!(%Call{
      session_id: ctx.session.id,
      turn: ctx.turn,
      tool: tool,
      arguments: args,
      outcome: outcome,
      answer: answer
    })
  end

  @doc "The tools that the sessions `ids` asked for and their task had no answer for."
  @spec unanswered([Ecto.UUID.t()]) :: [String.t()]
  def unanswered(ids) do
    Repo.all(
      from c in Call,
        where: c.session_id in ^ids and c.outcome == :no_answer,
        distinct: true,
        order_by: c.tool,
        select: c.tool
    )
  end

  @doc "Every call of Ontic's tools that the session `id` tried, in order, whatever it was told."
  @spec calls(Ecto.UUID.t()) :: [Call.t()]
  def calls(id),
    do: Repo.all(from c in Call, where: c.session_id == ^id, order_by: c.inserted_at)
end
