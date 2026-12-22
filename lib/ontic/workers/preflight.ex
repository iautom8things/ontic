defmodule Ontic.Workers.Preflight do
  @moduledoc """
  Decision notes with applies_to "protect:path" cover that path and its children.
  The host chooses policy. A restricted launcher must certify on each call that
  the session sees only a read-only mount of this checkout, including Git metadata,
  and cannot reach the host or its writable mount through other tools. Ask alone
  grants no such guarantee. No stock launcher is certified by default.
  """
  import Ecto.Query
  alias Ontic.{Domains, Env, Ontology, Repo}
  alias Ontic.Agents.Version
  alias Ontic.Runtime.Profiles
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Sessions.Session

  def policy(%Session{mode: nil} = session) do
    mode =
      case Rows.get(session.id) do
        %{mode: mode} when not is_nil(mode) -> mode
        _ -> default_mode(session)
      end

    policy(%{session | mode: mode})
  end

  def policy(%Session{mode: mode}) when mode in [:run_free, :gate_answered], do: {:ok, :warn}

  def policy(%Session{} = session) do
    config = Env.get(__MODULE__, [])

    case {Keyword.get(config, :mode, :warn), config[:certify]} do
      {:warn, _} ->
        {:ok, :warn}

      {:enforce, certify}
      when is_function(certify, 1) and session.mode == :ask and is_binary(session.project_id) ->
        if certify.(session) == :read_only, do: {:ok, :enforce}, else: {:error, :uncertified}

      _ ->
        {:error, :uncertified}
    end
  end

  defp default_mode(session) do
    permission =
      session.agent_version_id &&
        Repo.one(
          from v in Version, where: v.id == ^session.agent_version_id, select: v.permission
        )

    permission || if(Profiles.native_policy?(session.harness), do: :ask, else: :run_free)
  end

  # Publication never acquires a fact slot. Writers may hold several
  # slots and share a project lock until their transaction commits.
  def with_rules(session, fun) do
    Repo.with_session_lock("profile_domain:#{session.harness}:#{session.profile}", fn ->
      if project = session.project_id do
        Repo.with_session_lock(Ontology.decision_key(project), fun)
      else
        fun.()
      end
    end)
  end

  def check(session, paths) do
    domain = Domains.domain_of({session.harness, session.profile})
    rules = Ontic.Ontology.Resolver.rules(session.project_id, domain)

    refs =
      for {ref, _, "protect:" <> path} <- rules, Enum.any?(paths, &matches?(&1, path)), do: ref

    {digest({2, session.project_id, domain, rules}), refs}
  end

  def digest(term),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(term)) |> Base.encode16(case: :lower)

  defp matches?(file, path) do
    path = normalize(path)
    file = normalize(file)
    path in ["", "."] or file == path or String.starts_with?(file, path <> "/")
  end

  defp normalize(path) do
    path
    |> String.normalize(:nfc)
    |> String.downcase()
    |> String.split("/", trim: true)
    |> Enum.reject(&(&1 == "."))
    |> Enum.join("/")
  end
end
