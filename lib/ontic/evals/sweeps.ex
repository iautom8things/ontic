defmodule Ontic.Evals.Sweeps do
  @moduledoc """
  Timed sweeps over an agent's text (ontic.evals_sweeps): which part to try
  without next, what the rounds of its experiments say together, and what the
  owner's yes, Undo and Skip do.

  Nobody has a sweep unless the owner set one up. It tries only the parts the
  owner marked, because no program can tell a rule that must stay from one that
  may go. One change is open at a time, so a sweep has at most one card.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Agents, Repo}
  alias Ontic.Evals.Sweeps.{Change, Sweep}
  alias Ontic.Evals.Verdict

  @type part :: %{text: String.t(), digest: String.t()}

  @doc """
  The parts of `text`: each paragraph and each item of a list at its left edge.
  Joined they are the text, so blank lines belong to the part before them.
  """
  @spec parts(String.t()) :: [part()]
  def parts(text) do
    text
    |> String.split(~r/(?<=\n)/, trim: true)
    |> Enum.chunk_while([], &chunk/2, &{:cont, joined(&1), []})
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&%{text: &1, digest: digest(String.trim(&1))})
  end

  defp chunk(line, []), do: {:cont, [line]}

  defp chunk(line, [last | _] = lines) do
    if String.starts_with?(line, "- ") or (blank?(last) and not blank?(line)),
      do: {:cont, joined(lines), [line]},
      else: {:cont, [line | lines]}
  end

  defp joined(lines), do: lines |> Enum.reverse() |> Enum.join()
  defp blank?(line), do: String.trim(line) == ""

  @doc "`text` without its first part of this `digest`, or nil when it has none."
  @spec without(String.t(), String.t()) :: String.t() | nil
  def without(text, digest) do
    parts = parts(text)

    case Enum.find_index(parts, &(&1.digest == digest)) do
      nil -> nil
      at -> parts |> List.delete_at(at) |> Enum.map_join(& &1.text)
    end
  end

  @doc """
  The part `sweep` tries next, or nil. It skips a part that was tried in this
  very text on this model, and one whose change the owner skipped or saved once.
  Nothing is next while a change is being tested or waits on the owner.
  """
  @spec next(Sweep.t()) :: part() | nil
  def next(%Sweep{} = sweep) do
    version = sweep.agent_id |> Agents.get() |> Agents.current_version()

    unless open?(sweep) do
      tried = tried(sweep.agent_id, digest(version.instructions), version.model)

      version.instructions
      |> parts()
      |> Enum.find(&(&1.digest in sweep.parts and &1.digest not in tried))
    end
  end

  defp open?(%Sweep{id: id}),
    do:
      Repo.exists?(
        from c in Change, where: c.sweep_id == ^id and c.status in [:testing, :waiting]
      )

  defp tried(agent_id, text_digest, model) do
    Repo.all(
      from c in Change,
        where: c.agent_id == ^agent_id,
        where:
          c.status in [:skipped, :saved] or (c.text_digest == ^text_digest and c.model == ^model),
        select: c.part
    )
  end

  @doc """
  What the rounds of a change say together, from the verdicts of each of its
  experiments, one experiment for each task.

    * `:drop`: a round hurts, is not known or was not tested, or the second
      round does not say what the first did.
    * `:confirm`: every first round came out right, so the second may start.
    * `:prove`: every second round and every safety round came out right too.
    * `:wait`: a round still runs.
  """
  @spec outcome([[Verdict.t()]]) :: :drop | :confirm | :prove | :wait
  def outcome([_ | _] = experiments) do
    states = Enum.map(experiments, &state/1)

    cond do
      :drop in states -> :drop
      Enum.all?(states, &(&1 == :proven)) -> :prove
      Enum.all?(states, &(&1 in [:first, :proven])) -> :confirm
      true -> :wait
    end
  end

  defp state(verdicts) do
    said = Map.new(verdicts, &{&1.round, &1.verdict})

    case {said[:first], said[:second], said[:safety]} do
      {nil, _, _} -> :running
      {first, _, _} when first not in [:helps, :no_difference_seen] -> :drop
      {_, nil, nil} -> :first
      {first, first, nil} -> :running
      {first, first, first} -> :proven
      _other -> :drop
    end
  end

  @doc """
  The owner's yes: saves the agent's text without the part as a new version. When
  the text is not the one the sweep tested, it saves nothing.
  """
  @spec save(Change.t()) :: {:ok, Change.t()} | {:error, :text_changed | :settled | term()}
  def save(%Change{} = change) do
    with %Change{status: :waiting} = change <- Repo.reload!(change),
         agent = Agents.get(change.agent_id),
         text = Agents.current_version(agent).instructions,
         {:same, true} <- {:same, digest(text) == change.text_digest},
         {:ok, %{version: version}} <-
           Agents.update(
             :owner,
             agent,
             %{instructions: without(text, change.part)},
             agent.version
           ) do
      {:ok, set!(change, status: :saved, saved_version: version.n)}
    else
      {:same, false} -> {:error, :text_changed}
      {:error, {:stale, _}} -> {:error, :text_changed}
      %Change{} -> {:error, :settled}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Takes a yes back: restores the version before it, and the card waits again. A
  version saved after it stays, and nothing is restored.
  """
  @spec undo(Change.t()) :: {:ok, Change.t()} | {:error, :text_changed | :settled | term()}
  def undo(%Change{} = change) do
    with %Change{status: :saved, saved_version: n} = change <- Repo.reload!(change),
         {:ok, _} <- Agents.restore_version(:owner, change.agent_id, n - 1, n) do
      {:ok, set!(change, status: :waiting, saved_version: nil)}
    else
      {:error, {:stale, _}} -> {:error, :text_changed}
      %Change{} -> {:error, :settled}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Skip: clears the card. The same change does not come back."
  @spec skip(Change.t()) :: {:ok, Change.t()} | {:error, :settled}
  def skip(%Change{} = change) do
    case Repo.reload!(change) do
      %Change{status: :waiting} = change -> {:ok, set!(change, status: :skipped)}
      _settled -> {:error, :settled}
    end
  end

  defp set!(change, fields), do: change |> Ecto.Changeset.change(fields) |> Repo.update!()

  @doc "The digest that names a text or a part."
  @spec digest(String.t()) :: String.t()
  def digest(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)
end
