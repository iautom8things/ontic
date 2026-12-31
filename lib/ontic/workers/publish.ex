defmodule Ontic.Workers.Publish do
  @moduledoc """
  Permission for one worker patch, in two short transactions with Git's work
  between them. Git writes to a private folder, so a refusal leaves the checkout
  untouched. No lock or transaction stays open while Git runs, so other
  saves go on.

    * `admit/5` checks before Git writes. It spends nothing.
    * `land/1` checks again once Git has written the files. It spends the
      approval and saves the receipt, so a patch that may no longer land costs
      no approval. The caller then has only to move the files and the index in.

  A project rule that changed in between does not stop the patch. The owner
  gets a report, saved with the receipt. Confirming a rule again is no change,
  and neither is a note that restricts nothing.
  """
  import Ecto.Query
  alias Ontic.{Domains, Holds, Ledger, Ontology, Pending, Repo}
  alias Ontic.Ontology.{Fact, Impact}
  alias Ontic.Runtime.Records
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Apply, Preflight, TruthCheck}

  @named_rules 5

  defdelegate submit(session_id, patch, check_id \\ nil), to: Apply

  def admit(session, candidate, patch, check_id, mode) do
    Repo.transaction(fn ->
      recheck!(session)
      {domain, rules} = seen = Preflight.rules(session)
      {version, refs} = Preflight.check(session, candidate.paths, seen)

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
        {:request, attrs}
      else
        lock_session!(session)
        check = approved!(attrs, check_id, candidate.identity)

        {:ok,
         %{
           session: session,
           attrs: attrs,
           check: check,
           identity: candidate.identity,
           files: length(candidate.paths),
           domain: domain,
           rules: rules
         }}
      end
    end)
    |> case do
      # The secret scan of the request runs with no transaction open. A rule
      # that changes meanwhile makes its approval match nothing.
      {:ok, {:request, attrs}} -> request(attrs, session, candidate.identity)
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  def land(%{session: session, attrs: attrs} = admitted) do
    Repo.transaction(fn ->
      # Rule writers share this lock, so take it alone. A rule is then either
      # saved and seen here, or saved after this commits.
      Domains.share_mapping!(session)
      if id = session.project_id, do: Repo.advisory_lock!(Ontology.decision_key(id))
      recheck!(session)
      lock_session!(session)
      {domain, rules} = Preflight.rules(session)
      if domain != admitted.domain, do: Repo.rollback({:refused, "Profile access changed."})

      check =
        attrs
        |> spend!(admitted.check, admitted.identity)
        |> Ecto.Changeset.change(published_at: DateTime.utc_now())
        |> Repo.insert_or_update!()

      with [_ | _] = changes <- changes(admitted.rules, rules),
           do: report!(check, admitted, changes)

      check
    end)
  end

  @doc "Gives back the approval and settles the report of a patch whose files or index never got into place."
  def withdraw(check) do
    {:ok, _} =
      Ledger.transact({:system, :gate}, "Withdrew a patch that did not land", fn change ->
        Repo.update!(Ecto.Changeset.change(check, published_at: nil))

        if id = check.hold_id do
          Repo.update_all(from(h in Holds.Hold, where: h.id == ^id),
            set: [used_at: nil, updated_at: DateTime.utc_now()]
          )
        end

        for item <- Pending.open_for(:report, "check_id", check.id),
            do: Pending.settle!(change, item, "The patch did not land.")

        {:ok, check}
      end)

    :ok
  end

  defp recheck!(session) do
    with {:error, reason} <- Impact.recheck(session), do: Repo.rollback(reason)
  end

  # The agent version holds the session's tool grants and never changes itself.
  defp lock_session!(session) do
    keys = [
      :agent_id,
      :agent_version_id,
      :project_id,
      :worktree,
      :harness,
      :profile,
      :mode,
      :kind
    ]

    case Records.lock_live_session(session.id) do
      %Session{} = live ->
        if Map.take(live, keys) != Map.take(session, keys), do: Repo.rollback(:session_changed)

      _ ->
        Repo.rollback(:invalid_worker)
    end
  end

  defp request(attrs, session, identity) do
    check = struct!(TruthCheck, Map.put(attrs, :id, Ecto.UUID.generate()))
    expires = DateTime.add(DateTime.utc_now(), 600)
    summary = "Apply patch #{check.patch_digest} once before #{DateTime.to_iso8601(expires)}."
    row = Map.put(attrs, :project_id, session.project_id)

    receipt = fn hold ->
      lock_session!(session)
      Repo.insert!(%{check | expires_at: expires, hold_id: hold.id})
    end

    with {:ok, hold} <-
           Holds.open_patch(row, summary, digest(attrs, expires, identity), receipt) do
      {:held, check.id, hold.ref}
    end
  end

  defp approved!(_attrs, nil, _identity), do: nil

  defp approved!(attrs, id, identity) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %TruthCheck{} = check <- Repo.get(TruthCheck, id),
         true <- TruthCheck.matches?(check, attrs, DateTime.utc_now()),
         true <- Holds.patch_approved?(check, digest(attrs, check.expires_at, identity)) do
      check
    else
      _ -> Repo.rollback(:invalid_approval)
    end
  end

  defp spend!(attrs, nil, _identity), do: struct!(TruthCheck, attrs)

  defp spend!(attrs, %{id: id}, identity) do
    with %TruthCheck{} = check <-
           Repo.one(from t in TruthCheck, where: t.id == ^id, lock: "FOR UPDATE"),
         true <- TruthCheck.matches?(check, attrs, DateTime.utc_now()),
         {:ok, _} <- Holds.spend_patch(check, digest(attrs, check.expires_at, identity)) do
      check
    else
      _ -> Repo.rollback(:invalid_approval)
    end
  end

  # Names no file, since paths are the worker's words and nothing screened them.
  # `rule_ids` hides the report from a session that may not see one of the rules.
  # Under `fact_ids`, Thumbs up would confirm them.
  defp report!(check, %{session: session} = admitted, changes) do
    worker = {:agent, session.agent_id, session.id, 1}
    refs = Enum.map(changes, &elem(&1, 0))

    rules =
      Repo.all(
        from f in Fact,
          join: n in assoc(f, :subject),
          where: f.ref in ^refs,
          select: {f.ref, %{id: f.id, name: n.name}}
      )
      |> Map.new()

    files = if admitted.files == 1, do: "1 file", else: "#{admitted.files} files"

    summary =
      "#{Pending.who(worker)} applied a patch for #{session.ticket_ref || "its worktree"} " <>
        "(#{files}, patch #{String.slice(check.patch_digest, 0, 12)}). A project rule changed " <>
        "while Git was writing it, so the patch was checked against the older rules. " <>
        "#{words(changes, rules)}."

    {:ok, _} =
      Ledger.transact({:system, :gate}, "Reported a rule change during a patch", fn _ ->
        {:ok,
         Pending.open!(worker, %{
           kind: :report,
           summary: summary,
           project_id: session.project_id,
           refs: %{
             "about" => "patch_rule_changed",
             "check_id" => check.id,
             "session_id" => session.id,
             "fact_refs" => refs,
             "rule_ids" => Enum.map(refs, &rules[&1].id),
             "expected" => expected(admitted.rules, refs)
           }
         })}
      end)
  end

  @doc "Whether the rules that a report names are again as its patch was checked against."
  @spec expected?(Pending.Item.t()) :: boolean()
  def expected?(%{refs: %{"expected" => %{} = then, "session_id" => id}}) do
    case Repo.get(Session, id) do
      nil ->
        false

      session ->
        {_domain, rules} = Preflight.rules(session)
        expected(rules, Map.keys(then)) == then
    end
  end

  def expected?(_older), do: false

  # A digest stands for each rule, and nil for one that did not restrict anything.
  defp expected(rules, refs) do
    rules = by_ref(rules)
    Map.new(refs, &{&1, if(rule = rules[&1], do: Preflight.digest(rule))})
  end

  defp by_ref(rules),
    do: Map.new(Impact.restricting(rules), fn {ref, _at, rule} -> {ref, rule} end)

  defp changes(before, now) do
    [before, now] = Enum.map([before, now], &by_ref/1)

    for ref <- before |> Map.merge(now) |> Map.keys() |> Enum.sort(), before[ref] != now[ref] do
      {ref,
       cond do
         is_nil(before[ref]) -> "added"
         is_nil(now[ref]) -> "removed"
         true -> "changed"
       end}
    end
  end

  defp words(changes, rules) do
    {named, rest} = Enum.split(changes, @named_rules)
    more = if rest == [], do: [], else: ["#{length(rest)} more changed"]

    Enum.join(
      for({ref, how} <- named, do: "“#{rules[ref].name}” (#{ref}) was #{how}") ++ more,
      ", "
    )
  end

  defp digest(attrs, expires, identity),
    do: "truth:" <> Preflight.digest({attrs, expires, identity})
end
