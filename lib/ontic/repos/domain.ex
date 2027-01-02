defmodule Ontic.Repos.Domain do
  @moduledoc "Classifies checkouts using the owner's boards, path rules and remote owners."

  alias Ontic.Repos

  def classify(path, remote_owner, boards) do
    path = Path.expand(path)
    config = Repos.config()
    rule = longest_rule(path, Keyword.get(config, :domain_rules, []))

    case {Enum.find(boards, &(Path.expand(&1.path) == path)), rule} do
      {%{domain: :personal}, _} -> {:personal, :bw_board}
      {%{domain: :work}, {^path, :personal}} -> {:personal, :domain_rule}
      {%{domain: :work}, _} -> {:work, :bw_board}
      {nil, {_, :personal}} -> {:personal, :domain_rule}
      {nil, {^path, :work}} -> {:work, :domain_rule}
      {nil, {_, :work}} -> work_owner(remote_owner, config)
      {nil, nil} -> {:personal, :default_personal}
    end
  end

  @doc """
  The domain of a checkout for a project the owner puts there, as `classify/3` with one
  exception: a repo with no remote at all among the work folders is work. Nobody's remote makes
  it personal, so a new work project can begin there. The catalog, which asks no owner, still
  calls it personal. `meta` is what `Ontic.Repos.GitMeta.read/2` gives with `details: true`.
  """
  def for_project(path, meta, boards) do
    case classify(path, meta.remote_owner, boards) do
      {:personal, :owner_not_work} when meta.no_remote? -> {:work, :no_remote}
      classified -> classified
    end
  end

  @doc """
  Whether a project of `domain` may have the checkout at `path`. The owner can keep a repo that
  `for_project/3` calls work in a personal project too, as the catalog has it.
  """
  def takes?(domain, path, meta, boards) do
    match?({^domain, _source}, classify(path, meta.remote_owner, boards)) or
      match?({^domain, _source}, for_project(path, meta, boards))
  end

  defp longest_rule(path, rules) do
    rules
    |> Enum.map(fn {prefix, domain} -> {Path.expand(prefix), domain} end)
    |> Enum.filter(fn {prefix, _} -> inside?(path, prefix) end)
    |> Enum.max_by(fn {prefix, domain} -> {byte_size(prefix), domain == :personal} end, fn ->
      nil
    end)
  end

  defp work_owner(owner, config) do
    if owner in Keyword.get(config, :work_owners, Ontic.Instances.Config.host().work_owners()),
      do: {:work, :domain_rule},
      else: {:personal, :owner_not_work}
  end

  @doc false
  def inside?(path, prefix),
    do: path == prefix or String.starts_with?(path, String.trim_trailing(prefix, "/") <> "/")
end
