defmodule Ontic.NativeRestore do
  @moduledoc false
  alias Ontic.{Agents, Runtime, TestEnv}

  def change!(suffix \\ "") do
    TestEnv.put(Ontic.Instances.Config, seed_set: :starter, enabled_harnesses: [:codex, :claude])
    TestEnv.put(Runtime.Profiles, check_installed: true)
    opt_in!()
    row = %{ready: true, version: "2.1.346", modes: [:run_free]}

    Ontic.HostCatalog.put_for_test(%{
      readiness: %{harnesses: %{claude: row}},
      profiles: %{claude: ["default"], codex: ["default"]}
    })

    {:ok, project} =
      Ontic.Projects.create(:owner, %{name: "Restore work" <> suffix, domain: :work})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "restore-agent" <> suffix,
        name: "Restore agent",
        project_id: project.id,
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "default",
        permission: :run_free
      })

    chief = {:agent, Agents.get("chief-of-staff").id, Ecto.UUID.generate(), 1}

    {:ok, %{item: item}} =
      Agents.update(chief, agent, %{harness: :codex, model: "gpt-6.3-astra", permission: :ask}, 1)

    item
  end

  # Pause only this task, after the SELECT has returned its original snapshot.
  def pause_after_read({source, id}, fun) do
    parent = self()
    repo = Ontic.Repo.get_dynamic_repo()

    task =
      Task.async(fn ->
        Ontic.Repo.put_dynamic_repo(repo)
        handler = {__MODULE__, self()}

        :ok =
          :telemetry.attach(
            handler,
            [:ontic, :repo, :query],
            &__MODULE__.pause/4,
            {self(), parent, source, id}
          )

        try do
          fun.()
        after
          :telemetry.detach(handler)
        end
      end)

    pid = task.pid

    receive do
      {:read, ^pid} -> task
    after
      5_000 -> raise "Restore never read #{source}"
    end
  end

  def pause(_, _, %{source: source, cast_params: [id | _]}, {pid, parent, source, id})
      when pid == self() do
    :telemetry.detach({__MODULE__, pid})
    send(parent, {:read, pid})

    receive do
      :resume -> :ok
    end
  end

  def pause(_, _, _, _), do: :ok

  def resume(task) do
    send(task.pid, :resume)
    Task.await(task)
  end

  def opt_in!, do: TestEnv.put(Runtime.Profiles.Native, run_free: [claude: "2.1.346"])
  def revoke!, do: TestEnv.put(Runtime.Profiles.Native, run_free: [])
  def current, do: Agents.current_version(Agents.get("restore-agent"))
end
