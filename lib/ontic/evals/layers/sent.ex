defmodule Ontic.Evals.Layers.Sent do
  @moduledoc """
  What Ontic sent a session, one row for each layer of a turn
  (ontic.evals.layers_saved).

  The instructions are saved with the first prompt of a process that takes
  them, the tools when the program asks for their list, and the context with
  the prompt that carries it. A text is saved once by its digest. The context
  keeps its digest and size alone: it quotes conversations, and their words
  stay in the program's own storage.

  A layer belongs to its session, so whoever may not read the session may not
  read its layers. Saving never stops a prompt: a failure is logged.
  """
  use Ontic, :schema

  import Ecto.Query

  alias Ontic.Evals.Layers
  alias Ontic.Evals.Layers.Text
  alias Ontic.Repo
  alias Ontic.Runtime.Launch
  alias Ontic.Sessions.Session

  require Logger

  @type t :: %__MODULE__{}

  schema "sent_layers" do
    field :session_id, Ecto.UUID
    field :turn, :integer
    field :position, :integer
    field :name, Ecto.Enum, values: [:agent, :writing_rule, :house_lines, :tools, :context]
    field :digest, :string
    field :bytes, :integer
    field :text, :string, virtual: true
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc """
  The instructions the program takes from `launch`. Codex, Antigravity and
  Grok take none for a conversation they resume.
  """
  @spec instructions(Launch.t()) :: [Layers.layer()]
  def instructions(%Launch{harness: harness, resume_id: id})
      when harness != :claude and is_binary(id),
      do: []

  def instructions(%Launch{layers: layers}), do: layers

  @doc "The layer of the `context` a prompt carries, none for nil."
  @spec context(String.t() | nil) :: [Layers.layer()]
  def context(text) when text in [nil, ""], do: []
  def context(text), do: [Layers.layer(:context, text)]

  @doc "The layer of the `tools` a session was answered with."
  @spec tools([map()]) :: [Layers.layer()]
  def tools(tools), do: [Layers.layer(:tools, Jason.encode!(tools))]

  @doc "Saves `layers` as sent to `session_id` in `turn`. A repeat changes nothing."
  @spec save(String.t(), pos_integer(), [Layers.layer()]) :: :ok
  def save(_session_id, _turn, []), do: :ok

  def save(session_id, turn, layers),
    do: if(Ontic.Env.get(:save_sent_layers, true), do: write(session_id, turn, layers), else: :ok)

  defp write(session_id, turn, layers) do
    now = DateTime.utc_now()

    # Sessions share texts. Saved in one order by all, two of them cannot wait on each other.
    texts =
      for %{name: name} = layer <- Enum.sort_by(layers, & &1.digest),
          name != :context,
          uniq: true do
        %{digest: layer.digest, text: layer.text, inserted_at: now}
      end

    rows =
      for {layer, position} <- Enum.with_index(layers) do
        layer
        |> Map.take([:name, :digest, :bytes])
        |> Map.merge(%{
          id: Ecto.UUID.generate(version: 7),
          session_id: session_id,
          turn: turn,
          position: position,
          inserted_at: now
        })
      end

    # Two statements and no transaction around them, so a text is locked only while it is written.
    Repo.insert_all(Text, texts, on_conflict: :nothing)
    Repo.insert_all(__MODULE__, rows, on_conflict: :nothing)
    :ok
  rescue
    error -> not_saved(session_id, error.__struct__)
  catch
    :exit, _reason -> not_saved(session_id, :exit)
  end

  # The error itself could quote a text.
  defp not_saved(session_id, why) do
    Logger.warning("the layers sent to session #{session_id} were not saved: #{inspect(why)}")
    :ok
  end

  @doc "What `session_id` was sent, in order, each with its `text` (nil for a context)."
  @spec list(String.t()) :: [t()]
  def list(session_id) do
    Repo.all(
      from s in __MODULE__,
        left_join: t in Text,
        on: t.digest == s.digest,
        where: s.session_id == ^session_id,
        select_merge: %{text: t.text}
    )
    |> Enum.sort_by(&{&1.turn, rank(&1.name), &1.position})
  end

  @doc """
  The newest `count` starts of an agent that carried instructions, each with
  its `session` and the `layers` it began with. A conversation that Codex,
  Antigravity or Grok resumed began earlier, so it is none. Nor is a run of an experiment,
  which tries a text the agent may never get. With `keep` only those of the newest 50 count
  that it leaves.
  """
  @spec starts(String.t(), pos_integer(), ([Session.t()] -> [Session.t()]) | nil) ::
          [%{session: Session.t(), layers: [t()]}]
  def starts(agent_id, count, keep \\ nil) do
    instructed =
      from l in __MODULE__,
        where: l.session_id == parent_as(:session).id and l.name == :house_lines

    sessions =
      Repo.all(
        from s in Session,
          as: :session,
          where: s.agent_id == ^agent_id and s.kind != :eval and exists(instructed),
          order_by: [desc: s.started_at],
          limit: ^if(keep, do: 50, else: count)
      )

    sessions = if keep, do: sessions |> keep.() |> Enum.take(count), else: sessions

    for session <- sessions do
      %{session: session, layers: session.id |> list() |> Enum.uniq_by(&{&1.name, &1.position})}
    end
  end

  defp rank(:context), do: 2
  defp rank(:tools), do: 1
  defp rank(_instructions), do: 0
end
