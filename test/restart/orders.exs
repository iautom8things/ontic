defmodule Ontic.RestartOrders do
  # The two stages of test/restart/machine.exs in which one agent has asked for work of
  # every kind when Ontic is killed: a helper in its turn, a busy worker with another one
  # queued behind it, a timer, a flow whose first step has ended, and one more helper that
  # waits in line, since those three take every place.
  #
  # "orders" gives the orders and prints WORKING. "collect" boots as after an update, three
  # hours later for the timer, waits for the answers and some time more for a second copy,
  # and prints "STATUS {...}" with every message the agent got.
  import Ecto.Query

  alias Ontic.{Flows, Helpers, Projects, Repo, Runtime, Threads, Tools}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Tools.Context
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Worker

  @queues [default: 5, delivery: 4, orchestration: 2, watches: 3]

  def stage?(stage), do: stage in ~w(orders collect)
  def queues, do: @queues

  # One worker place, and git answered by the worker tests' own fake.
  def config(dir) do
    env = [
      {"PATH", Path.expand("test/ontic/workers/bin") <> ":/usr/bin:/bin"},
      {"FAKE_TOOLS_LOG", Path.join(dir, "tools.log")}
    ]

    Application.put_env(:ontic, Ontic.Worktrees, env: env)
    Application.put_env(:ontic, Ontic.Workers, cap: 1)
    Application.put_env(:ontic, Ontic.Runtime.Places, limit: 3)
  end

  # Three hours pass while Ontic is down.
  def pass_time("collect") do
    for watch <- Repo.all(Watch) do
      watch
      |> Ecto.Changeset.change(
        next_run_at: DateTime.add(watch.next_run_at, -3, :hour),
        expires_at: DateTime.add(watch.expires_at, -3, :hour)
      )
      |> Repo.update!()
    end

    for job <- Repo.all(from j in Oban.Job, where: j.worker == "Ontic.Jobs.WatchTick") do
      job
      |> Ecto.Changeset.change(scheduled_at: DateTime.add(job.scheduled_at, -3, :hour))
      |> Repo.update!()
    end
  end

  def pass_time(_stage), do: :ok

  def run("orders", dir) do
    thread = garden!(dir)
    {:ok, id} = Runtime.start_session(thread.agent_id, thread_id: thread.id)
    :ok = Runtime.send_message(id, Ecto.UUID.generate(), "Plan the garden.")

    until(fn ->
      Repo.exists?(from t in Turn, where: t.session_id == ^id and not is_nil(t.ended_at))
    end)

    parent = Repo.get!(Session, id)
    ctx = Context.for_session(parent)

    {:ok, _helper} = Helpers.ask(parent, %{brief: "!hang", harness: "claude"})

    for {title, brief} <- [{"Dig", "!hang"}, {"Plant", "!reply Planted."}] do
      args = %{"prompt" => brief, "project" => "garden", "title" => title}
      {:ok, _started_or_queued} = Tools.Workers.call("workers.start", args, ctx)
    end

    timer = %{"label" => "Water", "delay_seconds" => 600}
    {:ok, _watch} = Tools.call(ctx, "watches.create", timer)

    {:ok, _run} =
      Flows.start_run(%{
        title: "Seeds",
        mode: :sequential,
        project_id: thread.project_id,
        parent_thread_id: thread.id,
        parent_session_id: id,
        domain: :personal,
        steps: [
          %{name: "look", prompt: "!reply Looked."},
          %{name: "buy", prompt: "!hang"}
        ]
      })

    # The helper, the first worker and the flow's second step are in a turn.
    until(fn ->
      open =
        from t in Turn,
          join: s in Session,
          on: s.id == t.session_id,
          where: is_nil(t.ended_at) and not is_nil(s.harness_session_id)

      steps = for r <- Flows.list_runs(), step <- r.steps, do: step.status
      Repo.aggregate(open, :count) == 3 and Enum.sort(steps) == [:completed, :running]
    end)

    {:ok, waiting} = Helpers.ask(parent, %{brief: "!reply Weeded.", harness: "claude"})
    true = Runtime.not_begun?(Repo.get!(Session, waiting.session_id))

    IO.puts("WORKING")
    Process.sleep(:infinity)
  end

  def run("collect", _dir) do
    until(fn -> Runtime.Recovery.ready?() end)
    # When one is lost, the status says which came.
    wait(fn -> length(messages()) >= 6 end, 300)

    # A second copy would come from a sweep or a late job.
    for _ <- 1..2 do
      Ontic.Jobs.ReliabilitySweep.run()
      Process.sleep(2_000)
    end

    workers =
      for w <- Repo.all(from w in Worker, order_by: w.inserted_at) do
        %{
          title: w.title,
          status: w.status,
          sessions:
            Repo.aggregate(from(s in Session, where: s.ticket_ref == ^w.ticket_ref), :count)
        }
      end

    status = %{
      messages: messages(),
      workers: workers,
      flows: for(r <- Flows.list_runs(), do: r.status),
      notes: Repo.aggregate(from(i in Ontic.Pending.Item, where: i.kind == :report), :count)
    }

    IO.puts("STATUS " <> Jason.encode!(status))
    System.halt(0)
  end

  # A thread that may start workers in the repo of the project Garden.
  def garden!(dir) do
    Ontic.ToolsHelpers.seed!()
    repo = Path.join(dir, "garden")
    File.mkdir_p!(Path.join(repo, ".git"))

    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "personal"}, :personal)

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Garden",
        slug: "garden",
        domain: :personal,
        workdir: repo
      })

    {:ok, _} = Projects.Lead.ensure(:owner, project)
    project = Projects.get_by_slug("garden", as: :owner)

    :ok =
      Ontic.Repos.Catalog.put_for_test(%{
        repo_key: "octocat/garden",
        remote_owner: "octocat",
        basename: "garden",
        display_name: "garden",
        path: repo,
        alternate_paths: [],
        domain: :personal,
        domain_source: :domain_rule,
        bw_listed?: false,
        last_activity_at: DateTime.utc_now()
      })

    {:ok, thread} =
      Threads.create(project, %{title: "Garden", harness: :claude, profile: "personal"})

    thread
  end

  # What reached the thread that gave the orders, except the owner's own message.
  defp messages do
    Repo.all(
      from r in Inbox.Row,
        join: s in Session,
        on: s.id == r.session_id,
        where: not is_nil(s.thread_id) and s.kind == :chat and r.by != :owner,
        where: not is_nil(r.delivered_at),
        order_by: r.inserted_at,
        select: %{via: r.via, id: r.message_id}
    )
  end

  defp until(fun), do: wait(fun, 600) || raise("waited too long")

  defp wait(fun, n) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> Process.sleep(100) && wait(fun, n - 1)
    end
  end
end
