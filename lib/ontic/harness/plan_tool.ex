defmodule Ontic.Harness.PlanTool do
  @moduledoc """
  Whether a program is known to have the tool its agent keeps a step list with
  (ontic.runtime.session.req.plan_nudge). `Ontic.Runtime.Launch` asks an agent to keep one
  only then, because an agent without the tool types the list into the chat.

  A session's own start is the evidence, so the answer follows what this machine runs. Claude
  lists its tools, and the newest session of the model says whether the plan tool was among
  them. Codex and Grok list none, so the version of their newest session must be one the tool
  was tried on. Antigravity plans without being asked.
  """

  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo
  alias Ontic.Sessions.Session

  # From the first version it was tried on to the next major one.
  @tried %{codex: ">= 0.179.0 and < 1.0.0", grok: ">= 1.0.122 and < 2.0.0"}

  @spec known?(%{harness: atom(), model: String.t() | nil}) :: boolean()
  def known?(%{harness: :claude, model: model}) do
    sessions = from s in newest(:claude), where: s.model == ^model and not is_nil(s.plan_tool)
    Repo.one(from s in sessions, select: s.plan_tool) != false
  end

  def known?(%{harness: harness}) when is_map_key(@tried, harness) do
    version =
      Repo.one(
        from s in newest(harness), where: not is_nil(s.binary_version), select: s.binary_version
      )

    match?({:ok, _}, Version.parse(version || "")) and Version.match?(version, @tried[harness])
  end

  def known?(_version), do: false

  defp newest(harness) do
    from s in Session,
      where: s.harness == ^harness and s.source == "ontic",
      order_by: [desc: s.inserted_at],
      limit: 1
  end
end
