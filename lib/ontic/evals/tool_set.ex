defmodule Ontic.Evals.ToolSet do
  @moduledoc """
  The eval tool set (ontic.visibility.eval_tools_read_only): an eval
  session's version grants only the read tools among what the PM's
  definition grants, whatever else it grants. `Ontic.Tools.Context` narrows
  an eval session's version through `narrow/1`, so `tools/list` never
  names a write and a call to one answers not-granted and writes nothing.
  `Ontic.Runtime` launches an eval session on the same narrowed version, so
  it runs free, never asking the owner while a run waits on its turn, and
  mounts no mcpd server: the read tools are all Ontic's own.

  The list is of reads, so a tool added later stays out of eval sessions
  until it is named here: an eval run can never write a fact the next run
  cites.
  """
  alias Ontic.Agents.Version
  alias Ontic.Tools

  @reads ~w(
    ontology.search ontology.facts ontology.get ontology.explain ontology.neighbors
    status.agents status.project status.sessions status.since status.waiting status.workers
    bw.list bw.show bw.history archive.search archive.read_chunk conversations.read sources.read
    look.tokens watches.list pr.status recall
  )

  @doc "The read tools an eval session may be granted."
  @spec reads() :: [String.t()]
  def reads, do: @reads

  @doc """
  `version` granting only the read tools among those it grants, by name,
  running free with no mcpd mount.
  """
  @spec narrow(Version.t()) :: Version.t()
  def narrow(%Version{} = version) do
    names = for spec <- Tools.granted(version), spec.name in @reads, do: spec.name
    %{version | tools: names, permission: :run_free, mcpd_mounts: []}
  end
end
