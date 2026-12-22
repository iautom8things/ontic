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
