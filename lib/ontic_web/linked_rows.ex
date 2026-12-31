defmodule OnticWeb.LinkedRows do
  @moduledoc """
  The sidebar's actions on another machine's thread (ontic.web.shell.req.linked_rows): Settle,
  Snooze, Archive, Rename, Pin, Mark read and Mark unread, as a thread here has them.

  `run/4` moves the row at once, asks its machine and puts the row back with the reason when
  that machine refuses or does not answer. A worker's row keeps its own actions
  (`OnticWeb.RailTriage`) and takes Pin and Unpin where its machine does (`pins?` of
  `Ontic.Fleet.Remote.agents/1`). Pin takes an `at`, the time an unpin took away.
  """
  alias Ontic.Fleet.{Reach, Remote}
  alias Ontic.Threads
  alias OnticWeb.Live.Shell
  alias OnticWeb.RailTriage

  # What `OnticWeb.Peer.RowController` takes. The rest are acts of `OnticWeb.ThreadLive.Act`.
  @row_acts ~w(pin unpin unread)
  @acts @row_acts ++
          ~w(rename suggest_name attach_project fresh settle dismiss unsettle snooze wake archive read)

  # The row stays where it is until its machine's next snapshot tells more.
  @still ~w(suggest_name attach_project fresh)

  @doc "The menu's facts of a linked row: what it offers, or `why` it offers nothing."
  @spec menu(Remote.item(), boolean()) :: map()
  def menu(%{ref: ref, pins?: true, down: false} = agent, _open?) when is_binary(ref),
    do: %{pin: pinned(agent)}

  def menu(%{ref: ref}, _open?) when is_binary(ref), do: %{}

  # The owner opened its project to this machine, and the link gets a part of it alone.
  def menu(%{shared?: true} = agent, _open?)
      when not is_map_key(agent, :whole?) or agent.whole? != true,
      do: if(new = new_here(agent), do: %{new_here: new}, else: %{})

  def menu(%{down: true, instance: instance}, _open?),
    do: %{why: "#{Reach.away(instance)} You can change this thread once it is back."}

  # Plain has no chat of its own to put away, only threads.
  def menu(%{peer_key: "chat:" <> _, slug: "plain"}, _open?), do: %{}

  def menu(%{acts?: true} = agent, open?) do
    %{
      tuck: %{settled_at: agent[:settled_at], snoozed_until: agent[:snoozed_until]},
      pin: pinned(agent),
      record: if(thread?(agent), do: %{title: agent.name}),
      open?: open?,
      unread?: agent.unread_reply? == true and not open?,
      finished_at: agent.finished_at,
      live: if(agent.presence != :off, do: agent.session_id),
      named?: thread?(agent),
      # A thread of a project shared as a whole stays in it, and its agent is edited there.
      moves?: not agent.shared?,
      edit:
        if(not thread?(agent) and not agent.shared?,
          do: Remote.thread_path(agent.instance, agent.slug) <> "?edit=agent"
        ),
      new_here: new_here(agent)
    }
  end

  def menu(%{instance: instance}, _open?) do
    older = "#{instance} runs an older Ontic. Update it to change this thread from here."
    %{why: Reach.no_acts(instance, older)}
  end

  # A new thread in its project, where that machine may start one from here. An agent's own chat
  # that leads none opens one with the agent.
  defp new_here(%{shared?: true, project_slug: slug, instance: name}),
    do: if(is_binary(slug) and Remote.starts_opened?(name), do: %{machine: name, there: slug})

  defp new_here(%{peer_key: "chat:" <> _, lead?: false, instance: name} = agent) do
    if name in Remote.thread_machines(agent.domain || :all),
      do: %{machine: name, agent: agent.slug, name: agent.name}
  end

  defp new_here(%{project_slug: "" <> _ = slug, instance: name, domain: domain}) do
    if domain && name in Remote.thread_machines(domain), do: %{machine: name, there: slug}
  end

  defp new_here(_agent), do: nil

  # An older Ontic does not say since when.
  defp pinned(agent),
    do: %{pinned_at: if(agent.pinned, do: agent[:pinned_at] || DateTime.utc_now())}

  @doc "Whether a stuck linked row can be dismissed from here: a worker as its machine says, a chat that takes Settle."
  @spec dismiss?(Remote.item()) :: boolean()
  def dismiss?(%{ref: ref} = agent) when is_binary(ref), do: agent[:dismiss?] != false
  def dismiss?(agent), do: chat?(agent) and menu(agent, false)[:tuck] != nil

  @doc "Whether `slug` is a chat on `instance`, not a worker."
  @spec chat?(String.t(), String.t()) :: boolean()
  def chat?(instance, slug),
    do: Enum.any?(Remote.agents(), &(&1.instance == instance and &1.slug == slug and chat?(&1)))

  # A snapshot that was cut can name a worker's agent without its worker.
  defp chat?(%{ref: nil, peer_key: "" <> _ = key}), do: not String.starts_with?(key, "worker:")
  defp chat?(_agent), do: false

  @doc "What goes along with an act from the menu, or why it cannot be sent."
  @spec body(String.t(), map(), map()) :: {:ok, map()} | {:error, String.t()}
  def body("snooze", %{"pick" => pick}, _ctx) do
    case Threads.snooze_until(pick) do
      {:ok, until} -> {:ok, %{"at" => DateTime.to_iso8601(until)}}
      _past_or_bad -> {:error, "Pick a time still ahead to snooze this thread."}
    end
  end

  def body("read", _params, %{finished_at: %DateTime{} = at}),
    do: {:ok, %{"at" => DateTime.to_iso8601(at)}}

  def body("attach_project", %{"id" => id}, ctx) do
    name = Enum.find_value(ctx[:projects] || [], &(&1.id == id && &1.name))
    {:ok, %{"id" => id, "name" => name}}
  end

  def body(_act, _params, _ctx), do: {:ok, %{}}

  @doc "The projects of `instance` that its thread `slug` can move to, with the one it is in, or why there are none."
  @spec projects(String.t(), String.t()) ::
          {:ok, %{projects: [map()], current: String.t() | nil}} | {:error, String.t()}
  def projects(instance, slug) do
    case Remote.thread_act(instance, slug, "projects") do
      {:ok, %{"projects" => projects} = json} ->
        projects =
          for %{"id" => id, "name" => name} = project <- projects,
              do: %{id: id, name: name, domain: domain(project["domain"])}

        {:ok, %{projects: projects, current: json["current"]}}

      {:error, reason} ->
        {:error, refusal(reason, instance)}
    end
  end

  defp domain(text), do: Enum.find([:work, :personal], &(Atom.to_string(&1) == text))

  @doc "Runs `act` on the thread `slug` of `instance`. Answers the toast to put up, or [] for none."
  @spec run(String.t(), String.t(), String.t(), map()) :: RailTriage.toast() | []
  def run(instance, slug, act, body \\ %{}) when act in @acts do
    it? = &(&1.instance == instance and &1.slug == slug)

    case {Enum.find(Remote.agents(), it?), Remote.put_away_item(instance, slug)} do
      # A finished worker's row leaves with its pin, so Undo pins one that has no row.
      {nil, nil} when act == "pin" ->
        case Remote.row_act(instance, slug, act, body) do
          {:ok, _done} -> []
          {:error, reason} -> {:error, refusal(reason, instance)}
        end

      {nil, nil} ->
        {:error, "That thread is gone from #{instance}."}

      {nil, agent} ->
        run_away(agent, act, body)

      {agent, _away} ->
        was = Remote.move_row(instance, slug, change(act, body))

        case send_act(agent, act, body) do
          {:ok, done} ->
            told(act, agent, body, done)

          {:error, reason} ->
            Remote.move_row(instance, slug, was)
            {:error, refusal(reason, instance)}
        end
    end
  end

  @doc """
  Runs the turn of the stuck thread `slug` of `instance` again on its own login, as Retry on a
  row here does. `session` is the end the row showed, so a later one is never retried. An
  older Ontic takes it from the thread's page alone, where a login is picked.
  """
  @spec retry(String.t(), String.t(), String.t() | nil) :: RailTriage.toast()
  def retry(instance, slug, session) do
    case Remote.thread_act(instance, slug, "retry", %{"session_id" => session}) do
      {:ok, done} -> {:info, "Running it again on #{done["on"]}, on #{instance}."}
      {:error, reason} -> {:error, refusal(reason, instance)}
    end
  end

  # One that was put away. Its row leaves the fold at once, but for a new name or a pin.
  defp run_away(%{instance: instance} = agent, act, body) do
    change = if act in ~w(rename pin unpin) or act in @still, do: change(act, body)
    was = Remote.move_put_away(instance, agent.slug, change)

    case send_act(agent, act, body) do
      {:ok, done} ->
        for {project, kept} <- was, do: Remote.ask_put_away(instance, kept.count, project)
        told(act, agent, body, done)

      {:error, reason} ->
        Remote.put_away_again(instance, agent.slug, was)
        {:error, refusal(reason, instance)}
    end
  end

  @doc "Reads the reply of a linked thread that opened here."
  @spec opened(Remote.item() | nil) :: :ok
  def opened(%{shared?: true} = agent)
      when not is_map_key(agent, :whole?) or agent.whole? != true,
      do: :ok

  def opened(%{unread_reply?: true, acts?: true, down: false, finished_at: %DateTime{}} = agent) do
    {:ok, body} = body("read", %{}, agent)
    {:ok, _task} = Task.start(fn -> run(agent.instance, agent.slug, "read", body) end)
    :ok
  end

  def opened(_agent), do: :ok

  defp thread?(agent), do: match?("thread:" <> _, agent.peer_key)

  # An agent's own chat that was settled before it got stuck keeps its old time, which its
  # later end beats, so it is brought back first.
  defp send_act(agent, "dismiss", body) do
    if thread?(agent) do
      send_act(agent, "settle", body)
    else
      with {:ok, _back} <- send_act(agent, "unsettle", body), do: send_act(agent, "settle", body)
    end
  end

  defp send_act(agent, act, body) when act in @row_acts,
    do: Remote.row_act(agent.instance, agent.slug, act, body)

  defp send_act(agent, act, body),
    do: Remote.thread_act(agent.instance, agent.slug, there(agent, act), body)

  # An agent's own chat takes its settle and snooze under names of their own.
  defp there(agent, act) when act in ~w(settle unsettle snooze wake),
    do: if(thread?(agent), do: act, else: "chat_" <> act)

  defp there(_agent, act), do: act

  defp change("rename", %{"title" => title}), do: %{"name" => title}

  defp change("pin", body),
    do: %{
      "pinned" => true,
      "pinned_at" => body["at"] || DateTime.to_iso8601(DateTime.utc_now())
    }

  defp change("unpin", _body), do: %{"pinned" => false, "pinned_at" => nil}
  defp change("read", _body), do: %{"unread_reply" => false}
  defp change("unread", _body), do: %{"unread_reply" => true}
  defp change(act, _body) when act in @still, do: %{}
  # What is stuck always shows, so it leaves only as one that is off.
  defp change("dismiss", _body), do: %{"open" => false, "presence" => "off"}
  defp change(_put_away, _body), do: %{"open" => false}

  # What that machine answered is part of the toast. An older one does not say which name it
  # took away, so there Undo has nothing to put back.
  defp told("suggest_name", agent, _body, %{"record" => %{"title" => "" <> title}} = done) do
    Remote.move_row(agent.instance, agent.slug, %{"name" => title})
    text = "Named it “#{title}”."

    case done["was"] do
      %{"title" => was, "title_source" => source} ->
        undo(text, "restore_name", agent, %{title: was || "", source: source || ""})

      _none ->
        {:info, text}
    end
  end

  defp told("attach_project", agent, %{"name" => "" <> project}, _done),
    do: {:info, "Moved “#{agent.label}” to #{project}."}

  defp told("attach_project", agent, _body, _done),
    do: {:info, "Took “#{agent.label}” out of its project."}

  defp told("fresh", _agent, _body, %{"outcome" => "fresh"}),
    do: {:info, "Fresh session ready. Memory and timers preserved."}

  defp told("fresh", _agent, _body, _done),
    do: {:info, "That session already ended. The next message starts a new one."}

  defp told(act, agent, body, _done), do: said(act, agent, body)

  defp said("settle", agent, _body), do: undo("Settled “#{agent.label}”.", "unsettle", agent)
  defp said("dismiss", agent, _body), do: undo("Dismissed “#{agent.label}”.", "unsettle", agent)
  defp said("archive", agent, _body), do: undo("Archived this thread.", "unarchive", agent)

  defp said("pin", agent, _body), do: undo("Pinned “#{agent.label}”.", "unpin", agent)

  defp said("unpin", agent, _body) do
    at = if agent[:pinned_at], do: %{at: DateTime.to_iso8601(agent.pinned_at)}, else: %{}
    undo("Unpinned “#{agent.label}”.", "pin", agent, at)
  end

  defp said(back, agent, _body) when back in ~w(unsettle wake),
    do: {:info, "Brought back “#{agent.label}”."}

  defp said("snooze", agent, %{"at" => at}) do
    {:ok, until, _offset} = DateTime.from_iso8601(at)
    undo("Snoozed until #{Ontic.Stamp.stamp(until)}.", "wake", agent)
  end

  defp said(_act, _agent, _body), do: []

  defp undo(text, act, agent, values \\ %{}) do
    at = {agent.instance, agent.slug}
    {:info, Shell.linked_undo_flash(text, there(agent, act), at, values)}
  end

  defp refusal({:refused, words}, _instance), do: words

  defp refusal(:updating, instance),
    do: "#{instance} runs an older Ontic that cannot do this from here yet. Update it first."

  defp refusal(_reason, instance), do: "#{instance} did not answer. Nothing changed."
end
