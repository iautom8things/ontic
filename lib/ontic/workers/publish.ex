defmodule Ontic.Workers.Publish do
  @moduledoc """
  Commit the receipt and spend the exact exception before Git can write.
  A failed checkout leaves an unpublished receipt and requires fresh approval.
  """
  import Ecto.Query
  alias Ontic.{Holds, Repo}
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Apply, Preflight, TruthCheck}

  defdelegate submit(session_id, patch, check_id \\ nil), to: Apply

  def authorize(session, candidate, patch, check_id, mode) do
    Repo.transaction(fn ->
      case Ontic.Ontology.Impact.recheck(session) do
        :ok -> :ok
        {:error, reason} -> Repo.rollback(reason)
      end

      {version, refs} = Preflight.check(session, candidate.paths)

      attrs = %{
        agent_id: session.agent_id,
        session_id: session.id,
        worktree: session.worktree,
        base: candidate.base,
        tree: candidate.tree,
        patch_digest: :crypto.hash(:sha256, patch) |> Base.encode16(case: :lower),
        rule_version: version,
        refs: refs,
        mode: mode
      }

      if mode == :enforce and refs != [] and is_nil(check_id) do
        # Let the ledger screen the request before locking the live session.
        result = request(attrs, session.project_id, candidate.identity)
        lock_session!(session)
        result
      else
        lock_session!(session)
        reserve(attrs, check_id, candidate.identity)
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp lock_session!(session) do
    keys = [:agent_id, :project_id, :worktree, :harness, :profile, :mode, :kind]

    case Records.lock_live_session(session.id) do
      %Session{} = live ->
        if Map.take(live, keys) != Map.take(session, keys), do: Repo.rollback(:session_changed)

      _ ->
        Repo.rollback(:invalid_worker)
    end
  end

  defp request(attrs, project_id, identity) do
    check = struct!(TruthCheck, attrs)
    expires = DateTime.add(DateTime.utc_now(), 600)
    summary = "Apply patch #{check.patch_digest} once before #{DateTime.to_iso8601(expires)}."
    row = Map.put(attrs, :project_id, project_id)

    with {:ok, hold} <- Holds.open_patch(row, summary, digest(attrs, expires, identity)) do
      check = Repo.insert!(%{check | expires_at: expires, hold_id: hold.id})
      {:held, check.id, hold.ref}
    end
  end

  defp reserve(attrs, nil, _), do: {:ok, Repo.insert!(struct!(TruthCheck, attrs))}

  defp reserve(attrs, id, identity) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %TruthCheck{} = check <-
           Repo.one(from t in TruthCheck, where: t.id == ^id, lock: "FOR UPDATE"),
         true <- TruthCheck.matches?(check, attrs, DateTime.utc_now()),
         {:ok, _} <- Holds.spend_patch(check, digest(attrs, check.expires_at, identity)) do
      {:ok, check}
    else
      _ -> Repo.rollback(:invalid_approval)
    end
  end

  defp digest(attrs, expires, identity),
    do: "truth:" <> Preflight.digest({attrs, expires, identity})
end
