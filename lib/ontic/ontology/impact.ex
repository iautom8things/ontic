defmodule Ontic.Ontology.Impact do
  @moduledoc """
  Owner directives govern Ontic-managed operations only. An account is the
  harness/profile pair. Evaluate both snapshots, including operations with no
  prior matching rule. A binding records the decision, never grants access.
  """
  import Ecto.Query
  alias Ontic.{Domains, Ontology, Repo, Runtime}
  alias Ontic.Ontology.{Resolver, RuntimeBinding}
  alias Ontic.Projects.Project
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Tools.Tokens

  # Project policy can prohibit a work profile even on a shared personal project.
  # Never include private rule text or references in a refusal or correction.
  def rules(id) do
    Resolver.rules(id, :personal)
    |> Enum.filter(fn
      {_, _, {:deny, _, _, _}} -> true
      {_, _, "protect:" <> _} -> true
      _ -> false
    end)
  end

  defp denial(pick, rules) do
    Enum.find_value(rules, fn
      {ref, _, {:deny, kind, harness, value}} ->
        actual = if kind == "model", do: pick.model, else: pick.profile
        if to_string(pick.harness) == harness and value == actual, do: {ref, kind}

      _ ->
        nil
    end)
  end

  def authorize(project_id, pick), do: check(pick, rules(project_id))

  defp check(pick, rules) do
    case denial(pick, rules) do
      nil -> :ok
      {_, kind} -> {:error, {:refused, "A project agreement prohibits this #{kind}."}}
    end
  end

  # Side chats never resume. Pin their policy across preparation and exec
  # without holding a transaction or rereading the same rules at each step.
  def with_side_chat_policy(nil, _, fun), do: fun.()

  def with_side_chat_policy(project, profile, fun) do
    Domains.with_profile_lock({:claude, profile}, fn ->
      Repo.with_session_lock(Ontology.decision_key(project.id), fun, shared: true)
    end)
  end

  # A side chat resolves its rules once in admit/4 under the session locks.
  def before_plan(:side_chat, _, _), do: :ok
  def before_plan(_, project, version), do: authorize(project && project.id, version)

  def before_exec(%Session{kind: :side_chat}), do: :ok
  def before_exec(session), do: recheck(session)

  def admit(nil, _, _, fun) do
    Repo.transaction(fn -> admitted(fun.(), []) end)
  end

  def admit(project, pick, kind, fun) do
    Repo.transaction(fn ->
      unless kind == :side_chat do
        Repo.advisory_shared_lock!("profile_domain:#{pick.harness}:#{pick.profile}")
        Repo.advisory_shared_lock!(Ontology.decision_key(project.id))
      end

      rules = rules(project.id)

      unless Domains.allowed?(project, {pick.harness, pick.profile}),
        do: Repo.rollback({:refused, "Profile access changed."})

      case check(pick, rules) do
        :ok ->
          admitted(fun.(), rules)

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
  end

  # Issue the bearer while admission still holds both locks. Session.init
  # checks again after launch preparation, immediately before exec.
  defp admitted(session, rules) do
    unless session.kind == :side_chat and rules == [] do
      bind(session.kind, session.id, session.project_id, session, rules, false)
    end

    {:ok, token} = Tokens.issue(session.id)
    {session, token}
  end

  def recheck(%Session{} = row, operation \\ nil) do
    if row.project_id && Repo.in_transaction?(),
      do: Repo.advisory_shared_lock!(Ontology.decision_key(row.project_id))

    rules = rules(row.project_id)

    if operation do
      {kind, id} = operation
      bind(kind, id, row.project_id, row, rules)
    end

    if is_nil(row.project_id) or
         Domains.allowed?(%Project{id: row.project_id}, {row.harness, row.profile}),
       do: check(row, rules),
       else: {:error, {:refused, "Profile access changed."}}
  end

  def session(id) do
    case id && Repo.get(Session, id) do
      nil -> :ok
      row -> recheck(row)
    end
  end

  def bind_session(operation, id, session_id) do
    if row = session_id && Repo.get(Session, session_id) do
      bind(operation, id, row.project_id, row)
    end
  end

  def bind(operation, id, project_id, pick),
    do: bind(operation, id, project_id, pick, rules(project_id))

  defp bind(operation, id, project_id, pick, rules) do
    blocked =
      denial(pick, rules) != nil or
        (not is_nil(project_id) and
           not Domains.allowed?(%Project{id: project_id}, {pick.harness, pick.profile}))

    bind(operation, id, project_id, pick, rules, blocked)
  end

  defp bind(operation, id, project_id, pick, rules, blocked) do
    revisions =
      for {ref, at, directive} <- rules,
          is_tuple(directive) or operation in [:hold, "hold"],
          into: %{},
          do: {ref, DateTime.to_iso8601(at)}

    RuntimeBinding.save(operation, id, project_id, pick, revisions, blocked)
  end

  def premise(derived, premise) do
    RuntimeBinding.save(
      :premise,
      derived <> "/" <> premise.id,
      premise.project_id,
      %{harness: nil, profile: nil, model: nil},
      %{premise.ref => DateTime.to_iso8601(premise.updated_at)},
      false
    )
  end

  def changing(nil, _, fun), do: fun.()

  def changing(project_id, change_id, fun) do
    Repo.advisory_lock!(Ontology.decision_key(project_id))
    previous = rules(project_id)
    result = fun.()
    proposed = rules(project_id)

    if previous != proposed do
      refresh_pending(project_id, proposed)

      for worker <- Repo.all(from s in live_workers(), where: s.project_id == ^project_id) do
        bind(:worker, worker.id, project_id, worker, proposed)

        with nil <- denial(worker, previous),
             {_, kind} <- denial(worker, proposed),
             true <- Domains.allowed?(%Project{id: project_id}, {worker.harness, worker.profile}) do
          correct(worker, change_id, "A project agreement now prohibits this #{kind}.")
        end
      end
    end

    result
  end

  def project_changed(%Project{id: id} = previous, updated, change_id) do
    before = Domains.snapshot_loaded(previous)
    after_change = Domains.snapshot_loaded(updated)
    rules = rules(id)
    refresh_pending(id, rules)

    for worker <- Repo.all(from s in live_workers(), where: s.project_id == ^id) do
      profile = {worker.harness, worker.profile}
      bind(:worker, worker.id, id, worker, rules)

      if Domains.snapshot_allowed?(before, profile) and
           not Domains.snapshot_allowed?(after_change, profile) and is_nil(denial(worker, rules)) do
        correct(worker, change_id, "This project no longer allows this profile.")
      end
    end
  end

  defp refresh_pending(project_id, rules) do
    queued =
      from w in Ontic.Workers.Worker,
        where: w.status == :queued,
        select: fragment("?::text", w.id)

    holds =
      from h in Ontic.Holds.Hold,
        where: h.status in [:pending, :approved] and is_nil(h.used_at),
        select: fragment("?::text", h.id)

    pending =
      from b in RuntimeBinding,
        where: b.project_id == ^project_id,
        where:
          (b.operation == "queue" and b.operation_id in subquery(queued)) or
            (b.operation == "hold" and b.operation_id in subquery(holds))

    for row <- Repo.all(pending),
        do: bind(row.operation, row.operation_id, project_id, row, rules)
  end

  def remapped(harness, profile, previous, proposed, change_id) do
    affected =
      from b in RuntimeBinding,
        where:
          b.harness == ^to_string(harness) and b.profile == ^profile and
            not is_nil(b.project_id) and b.operation in ["queue", "hold"],
        distinct: true,
        select: b.project_id

    for id <- Repo.all(affected), do: refresh_pending(id, rules(id))

    for worker <-
          Repo.all(
            from s in live_workers(),
              where: s.harness == ^harness and s.profile == ^profile and not is_nil(s.project_id)
          ) do
      rules = rules(worker.project_id)
      bind(:worker, worker.id, worker.project_id, worker, rules)

      if previous == :personal and proposed == :work and is_nil(denial(worker, rules)) and
           not Domains.allowed?(%Project{id: worker.project_id}, {harness, profile}) do
        correct(
          worker,
          change_id,
          "The account mapping no longer allows this profile on the project."
        )
      end
    end
  end

  defp live_workers, do: from(s in Session, where: s.kind == :worker and s.status != :ended)

  defp correct(worker, change_id, reason) do
    case Inbox.put(worker.id, %{
           by: :system,
           from: %{via: "Project policy"},
           message_id: "impact:" <> change_id,
           text:
             reason <> " Stop work and ask the owner to restart with an allowed configuration."
         }) do
      {:ok, row} ->
        Repo.query!("SELECT pg_notify('ontic_impact', $1)", [worker.id <> "/" <> row.id])

      :duplicate ->
        :ok
    end
  end

  # Called from the commit listener, including on reconnect. Core deduplicates
  # against the startup queue and waits for the active turn to finish.
  def dispatch do
    query =
      from r in Inbox.Row,
        join: s in ^live_workers(),
        on: r.session_id == s.id,
        where: r.via == "Project policy" and is_nil(r.delivered_at),
        order_by: [asc: r.inserted_at]

    for row <- Inbox.break_inserted_at_ties(Repo.all(query)),
        pid = Runtime.whereis(row.session_id) do
      send(pid, {:policy_correction, row.id})
    end
  end
end
