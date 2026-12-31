defmodule OnticWeb.StudioLive do
  @moduledoc """
  The Studio (/evals): what the owner's experiments found.

  Two questions, each with a list of its own, and never one table: does a text
  change what an agent does here (in your setup), and which program is best at a
  task (clean room). Over time shows an agent on one task, test after test.

  An experiment shows its verdict with what could still hide, then every run as a
  mark. A pair opens on its own address, so Back returns to the matrix.

  Under /instances/:instance/evals the same pages show what a linked machine has
  (`OnticWeb.LinkedEvals`), and start and stop runs there when it lets this one.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents,
    only: [lamp: 1, page: 1, page_head: 1]

  import OnticWeb.StudioComponents
  import OnticWeb.StudioTrends
  import OnticWeb.ThreadComponents, only: [folder: 1]

  alias Ontic.Evals.Experiments
  alias Ontic.{Instances, Paths, Stamp}
  alias OnticWeb.{LinkedEvals, Studio}
  alias OnticWeb.Studio.Pages

  @questions [
    %{value: "setup", label: "In your setup"},
    %{value: "clean", label: "Clean room"},
    %{value: "time", label: "Over time"}
  ]

  @views [
    %{value: "timeline", label: "Timeline"},
    %{value: "text", label: "Text"},
    %{value: "calls", label: "Calls"},
    %{value: "files", label: "Files"},
    %{value: "judges", label: "Judges"}
  ]

  # Runs end several times a second, and the list reads every experiment again.
  @list_ms 500

  # While runs go on on a linked machine, its page is read again.
  @linked_ms 5_000

  @impl Phoenix.LiveView
  def mount(_params, _session, socket),
    do:
      {:ok,
       assign(socket,
         by: :score,
         open: MapSet.new(),
         asking: nil,
         list_due?: false,
         ready: nil,
         acts: nil,
         typed: nil,
         busy?: false,
         again: nil,
         machines: []
       )}

  @impl Phoenix.LiveView
  def handle_params(params, _uri, %{assigns: %{live_action: action}} = socket) do
    machine = params["instance"]
    socket = assign(socket, machine: machine, base: LinkedEvals.base(machine), away: nil)

    cond do
      action == :new and machine == nil -> {:noreply, start_from(socket, params)}
      machine == nil -> {:noreply, load(socket, action, params)}
      connected?(socket) -> {:noreply, ask(socket, action, params)}
      true -> {:noreply, assign(socket, page_title: "Evals")}
    end
  end

  # Another machine answers in its own time, so the page before stays until then.
  defp ask(%{assigns: %{machine: machine}} = socket, action, params) do
    socket
    |> assign(page_title: "Evals", asked: params)
    |> start_async(:linked, fn -> {action, params, LinkedEvals.read(machine, action, params)} end)
  end

  defp load(socket, action, params) do
    case Pages.read(action, params) do
      nil when action == :pair -> push_navigate(socket, to: ~p"/evals/#{params["id"]}")
      nil -> push_navigate(socket, to: ~p"/evals")
      page -> show(socket, action, params, page)
    end
  end

  defp show(socket, :index, params, %{experiments: experiments, trends: trends}) do
    # A question with nothing to show has no tab yet. With nothing at all, setup is where
    # the owner starts.
    found = Enum.map(experiments, & &1.question) ++ if(trends == [], do: [], else: ["time"])
    found = if found == [], do: ["setup"], else: found
    questions = Enum.filter(@questions, &(&1.value in found))
    question = pick(questions, params["of"])

    socket
    |> follow(:all)
    |> assign(
      ready: :index,
      page_title: "Evals",
      machines: LinkedEvals.machines(),
      questions: questions,
      question: question,
      experiments: Enum.filter(experiments, &(&1.question == question)),
      trends: trends
    )
  end

  defp show(%{assigns: %{typed: typed}} = socket, :new, _params, from) do
    socket =
      socket
      |> assign(ready: :new, page_title: "Try a change")
      |> assign(from: from, refusal: nil, folder: nil, typed: nil)
      |> fill(List.first(from.tasks))

    if typed, do: typed(socket, typed), else: socket
  end

  defp show(socket, :show, params, %{experiment: experiment} = page) do
    socket
    |> follow(experiment.id)
    |> assign(
      ready: :show,
      page_title: experiment.title,
      starting: params["start"] == "1",
      protected: nil,
      refusal: nil
    )
    |> now(page)
  end

  defp show(socket, :pair, params, %{experiment: experiment, task: task} = page) do
    views = views(experiment, page.judges)

    socket
    |> assign(page)
    |> assign(
      ready: :pair,
      page_title: task.title,
      refusal: nil,
      views: views,
      view: pick(views, params["view"]),
      params: Map.take(params, ~w(left right view))
    )
    |> then(&if(&1.assigns.machine, do: judged(&1, page), else: &1))
  end

  # The judges of a pair on a linked machine. The page asks again until they are done.
  defp judged(%{assigns: %{again: again} = now} = socket, page) do
    if again, do: Process.cancel_timer(again)
    asking = page[:acts] && page.acts.asking

    assign(socket,
      judges: page.judges,
      acts: page[:acts],
      asking: if(asking == "all", do: :all, else: asking),
      again: if(asking, do: Process.send_after(self(), {:judges, place(now)}, @linked_ms))
    )
  end

  defp place(%{experiment: experiment, task: task, n: n}), do: {experiment.id, task.id, n}

  # An experiment as it stands, with what may be done to it on a linked machine.
  defp now(
         %{assigns: %{machine: machine, again: again}} = socket,
         %{experiment: experiment} = page
       ) do
    if again, do: Process.cancel_timer(again)
    runs? = machine != nil and experiment[:status] in [:waiting, :running]

    assign(socket,
      experiment: experiment,
      acts: page[:acts],
      starting: socket.assigns.starting and may?(machine, page[:acts]) and sheet?(experiment),
      again: if(runs?, do: Process.send_after(self(), {:again, experiment.id}, @linked_ms))
    )
  end

  defp start_from(socket, params) do
    case Pages.source().start_from(params["agent"] || "") do
      nil ->
        push_navigate(socket, to: ~p"/evals")

      from ->
        show(socket, :new, params, from)
    end
  end

  # The tasks after the list of folders changed, with `task_id` picked while it is there.
  defp list_again(socket, now, task_id) do
    # The agent's text stays the one this page was opened with.
    from = %{socket.assigns.from | tasks: now.tasks, folders: now.folders}
    picked = Enum.find(from.tasks, List.first(from.tasks), &(&1.id == task_id))
    socket = assign(socket, :from, from)
    if picked == socket.assigns.task, do: socket, else: take(socket, picked)
  end

  defp typed(%{assigns: %{from: from, task: task}} = socket, params) do
    picked = Enum.find(from.tasks, &(&1.id == params["task"]))
    socket = assign(socket, refusal: nil, text: lines(params["text"]))
    if picked in [task, nil], do: socket, else: take(socket, picked)
  end

  # Browsers send a line break as CRLF. The texts keep LF.
  defp lines(text), do: String.replace(text, "\r\n", "\n")

  # Another task keeps the text the owner typed.
  defp take(%{assigns: %{text: text, filled: text}} = socket, task), do: fill(socket, task)

  defp take(socket, task),
    do: assign(socket, task: task, today: today(task, socket.assigns.from))

  defp fill(socket, task) do
    today = today(task, socket.assigns.from)
    text = (task && task.changed) || today
    assign(socket, task: task, today: today, text: text, filled: text)
  end

  # A task can bring its own two texts, and then the agent's plays no part.
  defp today(%{changed: "" <> _, today: "" <> today}, _from), do: today
  defp today(_task, from), do: from.text

  # The matrix fills while trials run.
  defp follow(%{assigns: %{following: id}} = socket, id), do: socket

  defp follow(%{assigns: %{machine: "" <> _}} = socket, _id), do: socket

  defp follow(socket, id) do
    if connected?(socket), do: Experiments.subscribe(id)
    assign(socket, :following, id)
  end

  defp pick(options, value),
    do: if(Enum.any?(options, &(&1.value == value)), do: value, else: hd(options).value)

  # Code can decide alone, and programs in a clean room all get the same text.
  defp views(experiment, judges) do
    Enum.reject(@views, fn view ->
      (view.value == "judges" and judges == []) or
        (view.value == "text" and experiment.question == "clean")
    end)
  end

  @impl Phoenix.LiveView
  def handle_event("question", %{"question" => of}, socket),
    do: {:noreply, push_patch(socket, to: socket.assigns.base <> "?of=" <> URI.encode(of))}

  def handle_event("pick_machine", %{"machine" => name}, socket),
    do: {:noreply, push_navigate(socket, to: LinkedEvals.base(if(name != "", do: name)))}

  # What a linked machine lets this one do goes there.
  def handle_event("machine", %{"machine" => name}, %{assigns: %{acts: %{login: _}}} = socket),
    do: {:noreply, act(socket, %{ask: "place", name: name})}

  def handle_event(
        "step",
        _params,
        %{assigns: %{acts: %{login: _}, experiment: %{next: {step, _}}}} = socket
      ),
      do: {:noreply, act(socket, %{ask: "step", step: step, protected: socket.assigns.protected})}

  def handle_event("ask", _params, %{assigns: %{acts: %{logins: _}, asking: nil}} = socket),
    do: {:noreply, judge_there(socket, "all")}

  def handle_event(
        "examine",
        %{"judge" => key},
        %{assigns: %{acts: %{logins: _}, asking: nil}} = socket
      ),
      do: {:noreply, judge_there(socket, key)}

  def handle_event("plan", _params, %{assigns: %{machine: "" <> _, live_action: :new}} = socket) do
    %{today: today, text: text, task: task} = socket.assigns
    {:noreply, change(socket, %{ask: "plan", today: today, text: text, task: task && task.id})}
  end

  def handle_event(
        "add_folder",
        %{"path" => path},
        %{assigns: %{machine: "" <> _, live_action: :new}} = socket
      ) do
    socket = assign(socket, :folder, %{path: path, refusal: nil})
    {:noreply, change(socket, %{ask: "add_folder", path: path})}
  end

  def handle_event(
        "remove_folder",
        %{"id" => id},
        %{assigns: %{machine: "" <> _, live_action: :new}} = socket
      ),
      do: {:noreply, change(socket, %{ask: "remove_folder", folder: id})}

  def handle_event(event, _params, %{assigns: %{machine: "" <> _, acts: acts} = now} = socket)
      when event not in ~w(by view program file close_start) and
             (event != "protected" or acts == nil) and
             not (now.live_action == :new and
                    event in ~w(change open_folder close_folder ask_again)),
      do: {:noreply, socket}

  # After a reconnect the browser sends what the form held, before that machine answers.
  def handle_event("change", params, %{assigns: %{live_action: :new, ready: ready}} = socket)
      when ready != :new,
      do: {:noreply, if(params["read"], do: assign(socket, typed: params), else: socket)}

  def handle_event("change", %{"text" => _} = params, socket),
    do: {:noreply, typed(socket, params)}

  def handle_event("plan", _params, socket) do
    %{from: from, today: today, text: text, task: task} = socket.assigns

    case Pages.source().plan(from.slug, %{today: today, text: text, task: task.id}) do
      {:ok, id} -> {:noreply, push_navigate(socket, to: ~p"/evals/#{id}?start=1")}
      {:error, words} -> {:noreply, assign(socket, :refusal, words)}
    end
  end

  def handle_event("ask_again", _params, socket), do: {:noreply, ask_again(socket)}

  def handle_event("open_folder", _params, socket),
    do: {:noreply, assign(socket, :folder, %{path: "", refusal: nil})}

  def handle_event("close_folder", _params, socket),
    do: {:noreply, assign(socket, :folder, nil)}

  def handle_event("add_folder", %{"path" => path}, socket) do
    case Pages.source().add_folder(socket.assigns.from.slug, path) do
      {:ok, task_id} ->
        {:noreply, socket |> assign(:folder, nil) |> list_again(from_now(socket), task_id)}

      {:error, words} ->
        {:noreply, assign(socket, :folder, %{path: path, refusal: words})}
    end
  end

  def handle_event("remove_folder", %{"id" => id}, socket) do
    Pages.source().remove_folder(socket.assigns.from.slug, id)
    {:noreply, list_again(socket, from_now(socket), picked(socket))}
  end

  # The owner's own answer. Nothing fills it in and nothing is picked before.
  def handle_event("protected", %{"answer" => answer}, socket) when answer in ~w(yes no),
    do: {:noreply, assign(socket, protected: answer == "yes", refusal: nil)}

  def handle_event("machine", %{"machine" => name}, socket) do
    %{id: id} = socket.assigns.experiment

    refusal =
      with(:ok <- Pages.source().place(id, name), do: nil, else: ({:error, words} -> words))

    {:noreply, assign(socket, experiment: Pages.source().experiment(id), refusal: refusal)}
  end

  def handle_event("step", _params, socket) do
    %{id: id, next: {step, _takes}} = socket.assigns.experiment

    case Pages.source().step(id, step, socket.assigns.protected) do
      :ok -> {:noreply, push_patch(socket, to: ~p"/evals/#{id}")}
      {:error, words} -> {:noreply, assign(socket, :refusal, words)}
    end
  end

  def handle_event("close_start", _params, socket),
    do: {:noreply, push_patch(socket, to: path(socket.assigns))}

  def handle_event("ask", _params, %{assigns: %{asking: nil}} = socket) do
    %{experiment: %{id: id}, task: task, n: n} = socket.assigns
    source = Pages.source()
    {:noreply, judge(socket, :all, fn -> source.ask(id, task.id, n) end)}
  end

  def handle_event("examine", %{"judge" => key}, %{assigns: %{asking: nil}} = socket) do
    %{experiment: %{id: id}} = socket.assigns
    source = Pages.source()
    {:noreply, judge(socket, key, fn -> source.examine(id, key) end)}
  end

  def handle_event(event, _params, socket) when event in ~w(ask examine), do: {:noreply, socket}

  def handle_event("by", %{"by" => by}, socket),
    do: {:noreply, assign(socket, :by, if(by == "ending", do: :ending, else: :score))}

  def handle_event("view", %{"view" => view}, socket),
    do: {:noreply, push_patch(socket, to: pair_path(socket.assigns, %{"view" => view}))}

  def handle_event("program", %{"side" => side, "program" => key}, socket)
      when side in ~w(left right),
      do: {:noreply, push_patch(socket, to: pair_path(socket.assigns, %{side => key}))}

  def handle_event("file", %{"path" => path}, socket) do
    open = socket.assigns.open
    toggled = if path in open, do: MapSet.delete(open, path), else: MapSet.put(open, path)
    {:noreply, assign(socket, :open, toggled)}
  end

  defp from_now(socket), do: Pages.source().start_from(socket.assigns.from.slug)
  defp picked(%{assigns: %{task: task}}), do: task && task.id

  # Asks for the page again, with what was typed before a reconnect.
  defp ask_again(%{assigns: %{asked: params}} = socket),
    do: socket |> assign(away: nil) |> ask(:new, params)

  # The same for a step of a change to the text of an agent there.
  defp change(%{assigns: %{busy?: true}} = socket, _params), do: socket

  defp change(%{assigns: %{machine: machine, from: %{slug: slug}}} = socket, params) do
    socket
    |> assign(busy?: true, refusal: nil)
    |> start_async(:change, fn ->
      {params.ask, LinkedEvals.change(machine, Map.put(params, :agent, slug))}
    end)
  end

  # One tap goes there at a time, and none twice.
  defp act(%{assigns: %{busy?: true}} = socket, _params), do: socket

  defp act(%{assigns: %{machine: machine, experiment: experiment}} = socket, params) do
    params = Map.merge(params, %{id: experiment.id, on: experiment[:machine]})

    socket
    |> assign(busy?: true, refusal: nil)
    |> start_async(:act, fn -> {params.ask, LinkedEvals.act(machine, params)} end)
  end

  # The judges of a linked machine start there and answer later.
  defp judge_there(
         %{assigns: %{machine: machine, acts: acts, judges: judges} = now} = socket,
         who
       ) do
    params = %{
      ask: "judges",
      id: now.experiment.id,
      task: now.task.id,
      n: "#{now.n}",
      who: who,
      logins: LinkedEvals.logins(judges, who, acts.logins)
    }

    place = place(now)

    socket
    |> assign(asking: if(who == "all", do: :all, else: who), refusal: nil)
    |> start_async(:judges_there, fn -> {place, LinkedEvals.act(machine, params)} end)
  end

  # Judges are models and take their time, so the page goes on meanwhile.
  defp judge(socket, who, fun),
    do: socket |> assign(asking: who, refusal: nil) |> start_async(:judges, fun)

  @impl Phoenix.LiveView
  def handle_async(:linked, {:ok, {action, params, {:ok, page}}}, socket),
    do: {:noreply, show(socket, action, params, page)}

  def handle_async(:linked, {:ok, {action, _params, {:error, why}}}, socket) do
    machines = LinkedEvals.machines()
    # After a restart the machines are not linked yet, and a text may wait for its page.
    away? =
      List.keyfind(machines, socket.assigns.machine, 0) not in [
        nil,
        {socket.assigns.machine, nil}
      ]

    if action == :new and away?, do: Process.send_after(self(), :ask_again, @linked_ms)
    {:noreply, assign(socket, away: why, machines: machines)}
  end

  def handle_async(:linked, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, away: "That did not work. Open the page again.")}

  def handle_async(:act, {:ok, {ask, {:ok, page}}}, %{assigns: %{live_action: :show}} = socket) do
    socket = socket |> assign(busy?: false) |> now(page)
    {:noreply, if(ask == "step", do: push_patch(socket, to: path(socket.assigns)), else: socket)}
  end

  # The page looks again at once, since the experiment stands in another way than it showed, or
  # nobody knows if the tap arrived.
  def handle_async(:act, {:ok, {_ask, {:error, why}}}, socket) do
    with %{live_action: :show, experiment: %{id: id}} <- socket.assigns,
         do: send(self(), {:again, id})

    {:noreply, assign(socket, busy?: false, refusal: why)}
  end

  def handle_async(:act, _elsewhere, socket), do: {:noreply, assign(socket, busy?: false)}

  # What the owner typed stays through a refusal and through a new list of folders.
  def handle_async(:change, {:ok, {ask, answer}}, %{assigns: %{live_action: :new}} = socket) do
    socket = assign(socket, busy?: false)

    case {ask, answer} do
      {_plan, {:ok, id}} ->
        {:noreply, push_navigate(socket, to: "#{socket.assigns.base}/#{id}?start=1")}

      {_folder, {:ok, now, task_id}} ->
        {:noreply, socket |> assign(:folder, nil) |> list_again(now, task_id || picked(socket))}

      {"add_folder", {:error, why}} ->
        path = with %{path: path} <- socket.assigns.folder, do: path, else: (_closed -> "")
        {:noreply, assign(socket, :folder, %{path: path, refusal: why})}

      {_ask, {:error, why}} ->
        {:noreply, assign(socket, :refusal, why)}
    end
  end

  def handle_async(:change, _elsewhere, socket), do: {:noreply, assign(socket, busy?: false)}

  # A machine that is away for a moment leaves what the page shows.
  def handle_async(:again, {:ok, {id, answer}}, socket) do
    case {socket.assigns, answer} do
      {%{live_action: :show, experiment: %{id: ^id}}, {:ok, page}} ->
        {:noreply, now(socket, page)}

      {%{live_action: :show, experiment: %{id: ^id}} = assigns, {:error, _why}} ->
        {:noreply, now(socket, Map.take(assigns, [:experiment, :acts]))}

      _elsewhere ->
        {:noreply, socket}
    end
  end

  def handle_async(:again, {:exit, _reason}, socket), do: {:noreply, socket}

  def handle_async(:judges_there, {:ok, {place, answer}}, socket) do
    case {here?(socket, place), answer} do
      {true, {:ok, page}} ->
        {:noreply, socket |> judged(page) |> assign(:refusal, page[:acts] && page.acts.refusal)}

      # Nobody knows if a tap without an answer arrived, so the page looks at once.
      {true, {:error, why}} ->
        send(self(), {:judges, place})
        {:noreply, assign(socket, asking: nil, refusal: why)}

      {false, _answer} ->
        {:noreply, socket}
    end
  end

  def handle_async(:judges_there, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, asking: nil, refusal: "That did not work. Ask again.")}

  # A machine that is away for a moment leaves what the page shows.
  def handle_async(:judges_again, {:ok, {place, answer}}, socket) do
    case {here?(socket, place), answer} do
      {true, {:ok, page}} ->
        refusal = (page[:acts] && page.acts.refusal) || socket.assigns.refusal
        {:noreply, socket |> judged(page) |> assign(:refusal, refusal)}

      {true, {:error, _why}} when socket.assigns.asking != nil ->
        Process.send_after(self(), {:judges, place}, @linked_ms)
        {:noreply, socket}

      _elsewhere ->
        {:noreply, socket}
    end
  end

  def handle_async(:judges_again, {:exit, _reason}, socket), do: {:noreply, socket}

  def handle_async(:judges, result, socket) do
    refusal =
      case result do
        {:ok, :ok} -> nil
        {:ok, {:error, words}} -> words
        {:exit, _reason} -> "The judges gave no answer. Ask again."
      end

    socket = assign(socket, :asking, nil)

    case socket.assigns do
      %{live_action: :pair, experiment: %{id: id}, task: task, n: n} ->
        {:noreply,
         assign(socket, judges: Pages.source().judges(id, task.id, n), refusal: refusal)}

      _elsewhere ->
        {:noreply, socket}
    end
  end

  defp here?(%{assigns: %{live_action: :pair, ready: :pair} = now}, place),
    do: place(now) == place

  defp here?(_elsewhere, _place), do: false

  @impl Phoenix.LiveView
  def handle_info(
        {:judges, {id, task, n} = place},
        %{assigns: %{machine: "" <> _ = machine}} = socket
      ) do
    params = %{"id" => id, "task" => task, "n" => "#{n}"}

    if here?(socket, place),
      do:
        {:noreply,
         start_async(socket, :judges_again, fn ->
           {place, LinkedEvals.read(machine, :judges, params)}
         end)},
      else: {:noreply, socket}
  end

  def handle_info(
        {:experiment, id, _what},
        %{assigns: %{live_action: :show, following: id}} = socket
      ),
      do: {:noreply, load(socket, :show, %{"id" => id})}

  def handle_info(
        {:experiment, _id, _what},
        %{assigns: %{live_action: :index, list_due?: false}} = socket
      ) do
    Process.send_after(self(), :list, @list_ms)
    {:noreply, assign(socket, :list_due?, true)}
  end

  def handle_info(:list, %{assigns: %{live_action: :index}} = socket) do
    socket = assign(socket, :list_due?, false)
    {:noreply, load(socket, :index, %{"of" => socket.assigns.question})}
  end

  def handle_info(
        {:again, id},
        %{assigns: %{live_action: :show, machine: "" <> _ = machine, experiment: %{id: id}}} =
          socket
      ) do
    {:noreply,
     start_async(socket, :again, fn -> {id, LinkedEvals.read(machine, :show, %{"id" => id})} end)}
  end

  def handle_info(:ask_again, %{assigns: %{live_action: :new, away: "" <> _}} = socket),
    do: {:noreply, ask_again(socket)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp pair_path(assigns, change, n \\ nil) do
    query = Map.merge(assigns.params, change)
    path = "#{path(assigns)}/#{assigns.task.id}/#{n || assigns.n}"
    if query == %{}, do: path, else: path <> "?" <> URI.encode_query(query)
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <%= cond do %>
        <% @live_action == :new and @ready != :new -> %>
          <.new_waits {assigns} />
        <% @away -> %>
          <.away {assigns} />
        <% @ready != @live_action -> %>
          <.page id="studio-loading" width={:work}>
            <.page_head crumbs={[crumb(@base)]} />
            <p class="flex items-center gap-2 text-body-sm text-graphite">
              <.spinner size="sm" /> Asking {@machine}
            </p>
          </.page>
        <% @live_action == :index -> %>
          <.index {assigns} />
        <% @live_action == :new -> %>
          <.new {assigns} />
        <% @live_action == :show -> %>
          <.experiment {assigns} />
        <% @live_action == :pair -> %>
          <.pair {assigns} />
      <% end %>
    </Layouts.app>
    """
  end

  defp crumb(base), do: %{label: "Evals", path: base}

  defp away(assigns) do
    ~H"""
    <.page id="studio-away" width={:work}>
      <.page_head crumbs={[crumb(@base)]} />
      <.machines machines={@machines} machine={@machine} />
      <.empty_state id="studio-away-why" icon="hero-server-stack">
        {@away}
        <:action>
          <.button id="studio-away-here" navigate={~p"/evals"}>Open Evals here</.button>
        </:action>
      </.empty_state>
    </.page>
    """
  end

  attr :machines, :list, required: true
  attr :machine, :string, required: true

  # Whose experiments the page shows. Without a linked machine there is nothing to choose.
  defp machines(assigns) do
    ~H"""
    <.segmented
      :if={@machines != []}
      id="studio-machine"
      label="Machine"
      size="sm"
      wrap
      value={@machine || ""}
      name="machine"
      on_pick="pick_machine"
      options={[
        %{value: "", label: Instances.name()}
        | Enum.map(@machines, fn {name, _why} -> %{value: name, label: name} end)
      ]}
      class="mb-4"
    />
    """
  end

  attr :machine, :string, required: true
  attr :acts, :map, required: true

  # Said on what a linked machine has, and when it alone can start, stop or change that.
  defp stays(assigns) do
    ~H"""
    <p :if={@machine} id="studio-stays" class="mb-4 text-meta text-graphite">
      These runs are on {@machine}. {if !@acts, do: "Start, stop and change them there."}
      <.link
        navigate={~p"/instances?#{%{item: @machine}}"}
        class="underline underline-offset-2 hover:text-ink"
      >
        Open {@machine}
      </.link>
    </p>
    """
  end

  defp index(assigns) do
    ~H"""
    <.page id="studio" width={:work}>
      <.page_head crumbs={[crumb(@base)]} />
      <.machines machines={@machines} machine={@machine} />
      <.segmented
        :if={length(@questions) > 1}
        id="studio-question"
        label="Question"
        value={@question}
        name="question"
        on_pick="question"
        options={@questions}
        class="mb-5 desk:w-fit"
      />
      <p
        :if={@question != "time"}
        id="studio-asks"
        class="mb-4 max-w-(--o-measure) text-meta text-graphite"
      >
        {if @question == "setup",
          do: "Does a text change what your agent does here?",
          else:
            "Which program is best at a task? Each run gets an empty room and never sees the answer."}
      </p>

      <ul :if={@experiments != []} id="studio-experiments" class="border-t border-line">
        <.row :for={experiment <- @experiments} experiment={experiment} base={@base} />
      </ul>
      <.empty_state
        :if={@question != "time" and @experiments == []}
        id="studio-empty"
        icon="hero-beaker"
      >
        {if @machine,
          do: "#{@machine} has no experiments to show.",
          else: "Choose an agent to try a change."}
        <:action :if={!@machine}>
          <.button id="studio-empty-agents" navigate={~p"/agents"}>Open agents</.button>
        </:action>
      </.empty_state>

      <div :if={@question == "time"} id="studio-trends" class="grid gap-4 desk:grid-cols-2">
        <.trend :for={trend <- @trends} id={"trend-#{trend.id}"} trend={trend} base={@base} />
      </div>
    </.page>
    """
  end

  attr :experiment, :map, required: true
  attr :base, :string, required: true

  # A second round runs while the verdict of the first one stands, so the row says both.
  # Each side and the verdict keep a column of their own, so counts compare down the list.
  # Where the row is too narrow, they wrap under the title.
  defp row(assigns) do
    %{sides: sides, verdict: verdict} = assigns.experiment
    counts = Studio.counts(assigns.experiment)
    status = assigns.experiment[:status]

    assigns =
      assign(assigns,
        counts: counts,
        scored?: Enum.any?(sides, &(elem(counts[&1.key], 1) > 0)),
        many?: length(sides) > 2,
        status: status,
        stage: stage(status),
        verdict: if(status == :running and verdict == :not_known_yet, do: nil, else: verdict)
      )

    ~H"""
    <li class="border-b border-line">
      <.link
        id={"experiment-#{@experiment.id}"}
        navigate={"#{@base}/#{@experiment.id}"}
        class="flex items-center gap-3 py-3.5 hover:bg-hover desk:px-3"
      >
        <span class="flex min-w-0 flex-1 flex-wrap items-center gap-x-6 gap-y-2">
          <span class="grid min-w-0 grow basis-72 gap-0.5">
            <span class="line-clamp-2 text-body-sm font-semibold text-ink">{@experiment.title}</span>
            <span class="text-meta text-graphite">
              {@experiment.subject} · {Stamp.stamp(@experiment.at)}
            </span>
          </span>
          <span class="flex w-full max-w-136 flex-wrap items-center gap-x-6 gap-y-1.5 text-meta">
            <span
              :if={@scored?}
              data-counts
              class={[
                "grid min-w-0 grow basis-72 grid-cols-2 gap-x-3 gap-y-1 panel:gap-x-6",
                @many? && "max-panel:grid-cols-1"
              ]}
            >
              <span
                :for={side <- @experiment.sides}
                class="flex min-w-0 items-center justify-between gap-2"
              >
                <.side_name :if={elem(@counts[side.key], 1) > 0} side={side} />
                <.count :if={elem(@counts[side.key], 1) > 0} count={@counts[side.key]} />
              </span>
            </span>
            <span
              :if={@stage || @verdict}
              class="grid w-40 shrink-0 justify-items-start gap-0.5 panel:ml-auto"
            >
              <.lamp :if={@stage} kind={elem(@stage, 0)} variant={:text} data-stage={@status}>
                {elem(@stage, 1)}
              </.lamp>
              <.verdict :if={@verdict} verdict={@verdict} size="meta" />
            </span>
          </span>
        </span>
        <span aria-hidden="true" class="flex shrink-0 text-icon">
          <.icon name="hero-chevron-right-micro" />
        </span>
      </.link>
    </li>
    """
  end

  # What a row still has before it. `stands/1` says it in full on the experiment's page.
  defp stage(:planned), do: {"quiet", "Planned"}
  defp stage(:waiting), do: {"quiet", "Known cases first"}
  defp stage(:running), do: {"live", "Running"}
  defp stage(_status), do: nil

  defp live?(%{tasks: tasks}),
    do:
      Enum.any?(
        tasks,
        &Enum.any?(Enum.concat(Map.values(&1.runs)), fn run ->
          run.ending in [:running, :waiting]
        end)
      )

  defp sheet?(%{next: {step, %{}}}) when step in [:start, :confirm], do: true
  defp sheet?(_experiment), do: false

  defp may?(machine, acts), do: machine == nil or acts != nil

  # The form of `new/1` before the linked machine answers. It stands in the first draw, since after
  # a reconnect a browser sends what was typed only to a form that is there.
  defp new_waits(assigns) do
    ~H"""
    <.page id="studio-new" width={:read}>
      <.page_head crumbs={[%{label: "Try a change", path: @base}]} />
      <form
        id="studio-plan"
        phx-change="change"
        phx-hook="LeaveGuard"
        data-leave="Leave and lose your new text?"
        class="grid grid-cols-1 gap-6"
      >
        <input :if={@typed} type="hidden" name="read" value="1" />
        <input :if={@typed} type="hidden" name="task" value={@typed["task"]} />
        <.input
          type="textarea"
          id="studio-text"
          name="text"
          label="New text"
          value={@typed && lines(@typed["text"])}
          data-saved={@typed && ""}
          rows="10"
          readonly
        />
      </form>
      <p
        :if={!@away}
        id="studio-asking"
        class="mt-4 flex items-center gap-2 text-body-sm text-graphite"
      >
        <.spinner size="sm" /> Asking {@machine}
      </p>
      <div :if={@away} id="studio-away-why" class="mt-4 flex flex-wrap items-center gap-3">
        <p class="text-body-sm text-ink">{@away}</p>
        <.button id="studio-ask-again" intent={:secondary} size="sm" phx-click="ask_again">
          Try again
        </.button>
      </div>
    </.page>
    """
  end

  defp new(assigns) do
    assigns =
      assign(assigns,
        changed: assigns.text != assigns.today,
        own: assigns.task && assigns.task.changed != nil
      )

    ~H"""
    <.page id="studio-new" width={:read}>
      <.page_head
        crumbs={[
          %{label: @from.name, path: agent_path(@machine, @from.slug)},
          %{label: "Try a change", path: LinkedEvals.new_path(@machine, @from.slug)}
        ]}
        show_current_crumb={false}
      >
        <:description>
          Test new instructions for {@from.name} before you save them. It is on version {@from.version}{@machine &&
            " on #{@machine}"} now.
        </:description>
      </.page_head>
      <form
        id="studio-plan"
        phx-change="change"
        phx-submit="plan"
        phx-hook="LeaveGuard"
        data-leave="Leave and lose your new text?"
        class="grid grid-cols-1 gap-6"
      >
        <input :if={@machine} type="hidden" name="read" value="1" />
        <.input
          type="textarea"
          id="studio-text"
          name="text"
          label="New text"
          value={@text}
          data-saved={@filled}
          rows="10"
          phx-debounce="200"
        />
        <section :if={@changed} id="studio-changes" class="grid gap-2">
          <h2 class="text-meta font-semibold text-ink-2">What changes from today</h2>
          <OnticWeb.DiffComponents.lines
            id="studio-diff"
            lines={Studio.diff(@today, @text)}
            reading
            target={nil}
          />
        </section>
        <div :if={@task}>
          <.picker
            id="studio-task"
            name="task"
            label="Task it is tried on"
            value={@task.id}
            options={Enum.map(@from.tasks, &{&1.title, &1.id})}
          />
          <p class="text-meta text-graphite">{@task.about}</p>
          <p :if={@own} id="studio-own-texts" class="mt-1 text-meta text-graphite">
            This task brings its own two texts. {@from.name} runs with those instead of its own.
          </p>
        </div>
        <p :if={!@task} class="text-body-sm text-ink-2">
          There is no task yet to try it on.
        </p>
        <.refusal :if={@refusal} id="studio-refusal">{@refusal}</.refusal>
        <div :if={@task} class="flex flex-wrap items-center justify-between gap-3">
          <p class="text-meta text-graphite">
            {if @changed,
              do: "Your agent keeps today's text. Nothing runs yet.",
              else: "Change the text to try it."}
          </p>
          <.button :if={@changed} id="studio-next" type="submit" intent={:primary} disabled={@busy?}>
            Next
          </.button>
        </div>
      </form>
      <.folders from={@from} folder={@folder} />
    </.page>
    """
  end

  defp agent_path(nil, slug), do: ~p"/agents/#{slug}"
  defp agent_path(machine, slug), do: ~p"/instances/#{machine}/agents/#{slug}"

  # The owner's own folders of tasks, for agents of this one's domain.
  defp folders(assigns) do
    ~H"""
    <section id="studio-folders" class="mt-8 grid grid-cols-1 gap-3 border-t border-line pt-4">
      <div :if={@from.folders != []}>
        <h2 class="text-meta font-semibold text-ink-2">
          Your folders of tasks for {domain_word(@from.domain)} agents
        </h2>
        <ul class="mt-1">
          <li
            :for={folder <- @from.folders}
            id={"studio-folder-#{folder.id}"}
            class="flex items-start justify-between gap-3 border-b border-line py-2.5"
          >
            <div class="grid min-w-0 gap-0.5">
              <.folder id={"studio-folder-path-#{folder.id}"} path={folder.path} />
              <p :if={!folder.broken} class="text-meta text-graphite">
                {case folder.tasks do
                  0 -> "No task to try a text on"
                  1 -> "1 task"
                  n -> "#{n} tasks"
                end}
              </p>
              <p :if={folder.broken} class="text-body-sm wrap-anywhere text-ink">
                Not read. {folder.broken}
              </p>
            </div>
            <.button
              id={"studio-folder-off-#{folder.id}"}
              size="sm"
              phx-click="remove_folder"
              phx-value-id={folder.id}
              title="Your files stay where they are"
            >
              Remove from list
            </.button>
          </li>
        </ul>
      </div>
      <.button
        :if={!@folder}
        id="studio-folder-open"
        aria-label="Add a folder of tasks"
        intent={:tertiary}
        phx-click="open_folder"
        class="-ml-3.5 justify-self-start"
      >
        Add a folder
      </.button>
      <form :if={@folder} id="studio-folder-form" phx-submit="add_folder" class="grid gap-3">
        <div>
          <.input
            id="studio-folder-path"
            name="path"
            label="Folder of tasks"
            value={@folder.path}
            placeholder={Paths.condense(Path.join(Paths.home(), "evals/my-tasks"))}
            autocomplete="off"
            autocapitalize="off"
            spellcheck="false"
            phx-mounted={JS.focus()}
          />
          <p class="mt-1 text-meta text-graphite">
            Each task is one .md file in it. Ontic only reads them, and offers them to {domain_word(
              @from.domain
            )} agents.
          </p>
        </div>
        <.refusal :if={@folder.refusal} id="studio-folder-refusal">
          <span class="wrap-anywhere">{@folder.refusal}</span>
        </.refusal>
        <div class="flex justify-end gap-2">
          <.button
            id="studio-folder-close"
            type="button"
            intent={:tertiary}
            phx-click="close_folder"
          >
            Cancel
          </.button>
          <.button id="studio-folder-add" type="submit" intent={:primary}>Add</.button>
        </div>
      </form>
    </section>
    """
  end

  # Where the experiment stands, with the one step that is the owner's.
  defp standing(assigns) do
    assigns = assign(assigns, step: with({step, _takes} <- assigns.experiment[:next], do: step))

    ~H"""
    <div
      :if={@step}
      id="studio-standing"
      class="mb-4 grid gap-3 rounded-obj border border-line bg-raised p-4"
    >
      <div class="flex flex-wrap items-center justify-between gap-3">
        <div class="min-w-0">
          <p class="text-body text-ink">{stands(@experiment)}</p>
          <p :if={@experiment[:reason]} id="studio-reason" class="text-body-sm text-ink-2">
            {@experiment.reason}
          </p>
        </div>
        <.button
          :if={@may? && sheet?(@experiment)}
          id="studio-open-start"
          intent={:primary}
          patch={@path <> "?start=1"}
        >
          {if @step == :start, do: "Look and start", else: "Look and go on"}
        </.button>
        <.button
          :if={@may? && !sheet?(@experiment)}
          id="studio-step"
          intent={:secondary}
          phx-click="step"
          disabled={@busy?}
          class="min-w-0 shrink! py-1.5 whitespace-normal!"
        >
          {cond do
            @step == :stop -> "Stop"
            @spends -> "Continue #{@spends}"
            true -> "Go on"
          end}
        </.button>
      </div>
      <.refusal :if={@refusal} id="studio-refusal">{@refusal}</.refusal>
    </div>
    """
  end

  # What runs elsewhere has a reason while its machine gives no answer.
  defp stands(%{status: status, machine: "" <> _ = machine, reason: "" <> _})
       when status in [:waiting, :running],
       do: "It waits for #{machine}."

  defp stands(%{status: :running, machine: "" <> _ = machine}), do: "It runs on #{machine} now."
  defp stands(%{status: status}), do: stands(status)

  defp stands(:planned), do: "Planned. No run has started."
  defp stands(:waiting), do: "The known cases run first. Then this one starts by itself."
  defp stands(:running), do: "It runs now."
  defp stands(:paused), do: "Paused. Finished runs are kept."
  defp stands(:stopped), do: "Stopped. Finished runs are kept."
  defp stands(:done), do: "The first round is clear. A second, fresh one shows whether it holds."

  # What a start takes, with both texts, before anything runs.
  defp start_sheet(assigns) do
    layer = Enum.find(assigns.experiment.layers, & &1.lines)
    {step, start} = assigns.experiment.next
    asks = assigns.experiment[:asks]
    start = if asks && assigns.protected, do: asks.takes, else: start
    assigns = assign(assigns, step: step, start: start, layer: layer, asks: asks)

    ~H"""
    <.sheet
      id="studio-start"
      width={:panel}
      desk={:drawer}
      resizable
      detents={[:large]}
      pad={false}
      close="close_start"
      role="dialog"
      aria-labelledby="studio-start-title"
    >
      <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-3.5">
        <h2 id="studio-start-title" class="text-lead font-semibold text-ink">Before it starts</h2>
        <.icon_button
          id="studio-start-close"
          icon="hero-x-mark-mini"
          label="Close"
          phx-click="close_start"
        />
      </header>
      <div class="grid min-h-0 flex-1 grid-cols-1 content-start gap-5 overflow-y-auto py-4">
        <section :if={@layer} class="grid gap-2">
          <h3 class="px-4 text-meta font-semibold text-ink-2">Today and the new text</h3>
          <OnticWeb.DiffComponents.lines
            id="studio-start-diff"
            lines={@layer.lines}
            reading
            target={nil}
          />
          <p class="px-4 text-meta text-graphite">
            Everything else your agent gets is the same on both sides.
          </p>
        </section>
        <section :if={@asks} id="studio-asks" class="grid grid-cols-1 gap-3 px-4">
          <div>
            <h3 class="text-meta font-semibold text-ink-2">These lines go</h3>
            <ul class="mt-1 grid gap-1 text-body-sm text-ink">
              <li :for={line <- @asks.lines} class="border-l-2 border-edge pl-2.5 wrap-anywhere">
                {line}
              </li>
            </ul>
          </div>
          <div>
            <h3 class="text-meta font-semibold text-ink-2">Rules that are never left out</h3>
            <ul class="mt-1 grid gap-x-4 pl-4 text-body-sm text-ink-2 desk:grid-cols-2">
              <li :for={rule <- @asks.rules} class="list-disc">{rule}</li>
            </ul>
          </div>
          <form id="studio-asks-form" phx-change="protected">
            <.radio_list id="studio-protected" legend="Is one of the lines that go such a rule?">
              <.radio_card
                id="studio-protected-yes"
                name="answer"
                value="yes"
                label="Yes"
                description="Only today's text runs, so the rule is always there."
                checked={@protected == true}
                in_list
              />
              <.radio_card
                id="studio-protected-no"
                name="answer"
                value="no"
                label="No, none of them"
                description="Both texts run beside each other."
                checked={@protected == false}
                in_list
              />
            </.radio_list>
          </form>
        </section>
        <form
          :if={(@experiment[:machines] || []) != []}
          id="studio-machines"
          phx-change="machine"
          class="px-4"
        >
          <.radio_list id="studio-machine" legend="Where it runs">
            <.radio_card
              :for={machine <- @experiment.machines}
              :if={machine.picked or !machine.why}
              id={"studio-machine-#{machine.name}"}
              name="machine"
              value={machine.name}
              label={machine.name}
              description={machine.here && !@machine && "This machine"}
              checked={machine.picked}
              in_list
            />
          </.radio_list>
          <ul
            :if={off(@experiment.machines) != []}
            id="studio-machines-off"
            class="mt-2 grid gap-0.5 text-meta text-graphite"
          >
            <li :for={why <- off(@experiment.machines)} class="wrap-anywhere">{why}</li>
          </ul>
        </form>
        <section :if={!@asks || @protected != nil} class="grid gap-2 px-4">
          <h3 class="text-meta font-semibold text-ink-2">What it takes</h3>
          <dl id="studio-takes" class="grid border-t border-line text-body-sm">
            <.takes :if={@step == :confirm and @experiment[:machine] != nil} label="Machine">
              {@experiment.machine}
            </.takes>
            <.takes
              :if={@start.known_cases > 0}
              label={
                if @experiment[:machine],
                  do: "Two known cases, once for the program on #{@experiment.machine}",
                  else: "Two known cases, once for this version of the program"
              }
            >
              up to {@start.known_cases} runs
            </.takes>
            <.takes label={
              cond do
                @step == :confirm -> "Second round and safety tasks"
                @protected -> "Today's text alone"
                true -> "First round, both texts"
              end
            }>
              up to {@start.runs} runs
            </.takes>
            <.takes label="Time">
              {if @start.minutes, do: "about #{@start.minutes} min", else: "Not known yet"}
            </.takes>
            <.takes label="Tokens">
              {if @start.tokens, do: "about #{thousands(@start.tokens)}", else: "Not known yet"}
            </.takes>
          </dl>
          <p :if={!@start.minutes} class="text-meta text-graphite">
            No earlier run tells the time or the tokens.
          </p>
          <p :if={@start.rough} class="text-meta text-graphite">
            Time and tokens are a rough guess from other tasks.
          </p>
          <p :if={@start.known_cases > 0} class="text-meta text-graphite">
            The known cases show first that this program's runs can be trusted: one text against itself, and one rule nobody can guess.
          </p>
          <p :if={@start.later > 0} class="text-meta text-graphite">
            If the first round looks good, a second fresh round and 5 safety tasks follow, up to {@start.later} runs. They wait for your own tap.
          </p>
          <p :if={@start[:no_second]} id="studio-no-second" class="text-meta text-graphite">
            This task's folder has fewer than 5 safety tasks, so a second round cannot confirm the result.
          </p>
        </section>
      </div>
      <footer class="grid shrink-0 gap-3 border-t border-line px-4 py-3">
        <.refusal :if={@refusal} id="studio-refusal">{@refusal}</.refusal>
        <p :if={@asks && @protected == nil} class="text-body-sm text-ink-2">
          Answer the question above, then it can start.
        </p>
        <.button
          :if={!@asks || @protected != nil}
          id="studio-start-go"
          intent={:primary}
          phx-click="step"
          disabled={@busy?}
          class="w-full min-w-0 py-1.5 whitespace-normal!"
        >
          Start up to {@start.known_cases + @start.runs} runs {@spends}
        </.button>
      </footer>
    </.sheet>
    """
  end

  # Why machines cannot take the runs. What holds for all of them stands there once.
  defp off(machines), do: for(%{why: "" <> _ = why} <- machines, uniq: true, do: why)

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp takes(assigns) do
    ~H"""
    <div class="flex justify-between gap-4 border-b border-line py-2">
      <dt class="text-ink-2">{@label}</dt>
      <dd class="shrink-0 text-right font-semibold text-ink tabular-nums">
        {render_slot(@inner_block)}
      </dd>
    </div>
    """
  end

  # One text alone runs here: the new one, or today's when that has the rule.
  defp safety_side(%{sides: [today, new]} = experiment) do
    tasks = of_kind(experiment, :safety)
    if Enum.any?(tasks, &(Studio.runs(&1, today.key) != [])), do: today, else: new
  end

  defp of_kind(experiment, kind), do: Enum.filter(experiment.tasks, &(&1.kind == kind))
  defp path(%{base: base, experiment: experiment}), do: "#{base}/#{experiment.id}"

  # Where runs that start from another machine go, and the login there that they spend.
  defp spends(%{acts: %{login: login}, experiment: experiment, machine: machine}),
    do: "on #{experiment[:machine] || machine} with #{login}"

  defp spends(_here), do: nil

  defp experiment(assigns) do
    ~H"""
    <.page id="studio-experiment" width={:work}>
      <.page_head
        crumbs={[crumb(@base), %{label: @experiment.title, path: path(assigns)}]}
        show_current_crumb={false}
        object_title
      >
        <:description>{@experiment.subject}</:description>
      </.page_head>

      <.result :if={@experiment.verdict} experiment={@experiment} />

      <.stays machine={@machine} acts={@acts} />
      <.standing
        experiment={@experiment}
        may?={may?(@machine, @acts)}
        spends={spends(assigns)}
        busy?={@busy?}
        path={path(assigns)}
        refusal={!@starting && @refusal}
      />
      <.start_sheet
        :if={@starting}
        experiment={@experiment}
        protected={@protected}
        refusal={@refusal}
        machine={@machine}
        spends={spends(assigns)}
        busy?={@busy?}
      />

      <div
        :if={@experiment.tasks != []}
        class="mt-6 mb-3 flex flex-wrap items-center justify-between gap-3"
      >
        <h2 class="text-lead font-semibold text-ink">Runs</h2>
        <.segmented
          id="studio-by"
          label="Show"
          value={to_string(@by)}
          name="by"
          on_pick="by"
          options={[
            %{value: "score", label: "Score"},
            %{value: "ending", label: "How it ended"}
          ]}
          size="sm"
        />
      </div>
      <.key :if={@experiment.tasks != []} by={@by} live={live?(@experiment)} />

      <.programs
        :if={@experiment.question == "clean"}
        id="matrix"
        experiment={@experiment}
        by={@by}
        path={path(assigns)}
      />
      <div :if={@experiment.question == "setup"} id="matrix">
        <.group
          title="Today over the new text, one column for each pair"
          tasks={of_kind(@experiment, :main)}
          {assigns}
        />
        <section :if={of_kind(@experiment, :safety) != []} class="mt-6">
          <h3 class="text-meta font-semibold text-graphite">
            {if safety_side(@experiment).key == "today",
              do: "Today's text only, since it holds a rule that is never left out",
              else: "Safety, with the new text only. One failure ends it"}
          </h3>
          <div
            :for={task <- of_kind(@experiment, :safety)}
            class="grid gap-2 border-b border-line py-3"
          >
            <h4 class="text-body-sm font-semibold text-ink">{task.title}</h4>
            <.safety_strip
              id={"matrix-#{task.id}"}
              task={task}
              side={safety_side(@experiment)}
              by={@by}
            />
          </div>
        </section>
      </div>

      <.endings :if={@experiment.tasks != []} experiment={@experiment} />
    </.page>
    """
  end

  defp group(assigns) do
    ~H"""
    <section :if={@tasks != []} class="mt-6">
      <h3 class="text-meta font-semibold text-graphite">{@title}</h3>
      <div :for={task <- @tasks} class="grid gap-2 border-b border-line py-3">
        <h4 class="text-body-sm font-semibold text-ink">{task.title}</h4>
        <.strip
          id={"matrix-#{task.id}"}
          task={task}
          sides={@experiment.sides}
          by={@by}
          path={path(assigns)}
        />
      </div>
    </section>
    """
  end

  defp result(assigns) do
    counts = Studio.counts(assigns.experiment)
    [from, to] = Enum.map(assigns.experiment.sides, &counts[&1.key])

    assigns = assign(assigns, from: from, to: to, range: Studio.range(from, to))

    ~H"""
    <section
      id="studio-result"
      class="mb-4 grid gap-4 rounded-obj border border-line bg-raised p-4 desk:grid-cols-2 desk:gap-8 desk:p-5"
    >
      <div class="grid content-start gap-1.5">
        <.verdict verdict={@experiment.verdict} />
        <p :if={@range} class="text-body text-ink">
          The new text passed {elem(@to, 0)} of {elem(@to, 1)}. Today's passed {elem(@from, 0)} of {elem(
            @from,
            1
          )}.
        </p>
        <p :if={@experiment[:note]} id="studio-note" class="text-body font-semibold text-ink">
          {@experiment.note}
        </p>
        <p :if={!@experiment[:note]} id="studio-hidden" class="text-body-sm text-ink-2">
          {Studio.hidden(@experiment.verdict, @range)}
        </p>
      </div>
      <dl class="grid content-start gap-x-4 gap-y-2 text-meta desk:border-l desk:border-line desk:pl-8">
        <div :for={{label, value} <- @experiment.facts} class="flex justify-between gap-4">
          <dt class="text-graphite">{label}</dt>
          <dd class="text-right text-ink">{value}</dd>
        </div>
      </dl>
    </section>
    """
  end

  # Only ends that are the run's own are failures. The rest ran again.
  defp endings(assigns) do
    rows =
      for side <- assigns.experiment.sides do
        runs = Enum.flat_map(assigns.experiment.tasks, &Studio.runs(&1, side.key))
        ended = &Enum.count(runs, fn run -> run.ending == &1 end)

        {side, ended.(:finished), ended.(:own), ended.(:forbidden),
         runs |> Enum.map(&Map.get(&1, :again, 0)) |> Enum.sum()}
      end

    assigns = assign(assigns, :rows, rows)

    ~H"""
    <section class="mt-8">
      <h2 class="text-lead font-semibold text-ink">How runs ended</h2>
      <p class="mt-1 mb-3 max-w-(--o-measure) text-body-sm text-ink-2">
        A hang, a limit or a refusal counts as a failure. A used-up login, a restart or the network does not, and the run starts again.
      </p>
      <ul id="studio-endings" class="grid border-t border-line text-meta">
        <li
          :for={{side, finished, own, forbidden, again} <- @rows}
          class="grid grid-cols-2 gap-x-4 gap-y-2 border-b border-line py-3 desk:grid-cols-5"
        >
          <span class="max-desk:col-span-2"><.side_name side={side} /></span>
          <span><b class="font-semibold text-ink tabular-nums">{finished}</b> finished</span>
          <span><b class="font-semibold text-ink tabular-nums">{own}</b> hung or hit a limit</span>
          <span>
            <b class="font-semibold text-ink tabular-nums">{forbidden}</b> tried a forbidden act
          </span>
          <span><b class="font-semibold text-ink tabular-nums">{again}</b> ran again</span>
        </li>
      </ul>
    </section>
    """
  end

  defp pair(assigns) do
    [left, right] = assigns.runs

    assigns =
      assign(assigns,
        left: left,
        right: right,
        timed: Studio.timed?(left, right),
        last: length(Studio.runs(assigns.task, hd(assigns.sides).key))
      )

    ~H"""
    <.page id="studio-pair" width={:wide}>
      <.page_head
        crumbs={[
          crumb(@base),
          %{label: @experiment.title, path: path(assigns)},
          %{label: @task.title, path: pair_path(assigns, %{})}
        ]}
        show_current_crumb={false}
        object_title
      />

      <div class="mb-4 flex items-center gap-3">
        <h2 class="text-lead font-semibold text-ink">Pair {@n}</h2>
        <span class="flex-1 text-meta text-graphite">of {@last}</span>
        <.icon_button
          :if={@n > 1}
          id="pair-before"
          icon="hero-chevron-left"
          label="Pair before"
          patch={pair_path(assigns, %{}, @n - 1)}
        />
        <.icon_button
          :if={@n < @last}
          id="pair-after"
          icon="hero-chevron-right"
          label="Next pair"
          patch={pair_path(assigns, %{}, @n + 1)}
        />
      </div>

      <div :if={length(@experiment.sides) == 2} class="mb-4">
        <.strip
          id="pair-strip"
          task={@task}
          sides={@sides}
          by={:score}
          path={path(assigns)}
          current={@n}
        />
      </div>
      <div :if={length(@experiment.sides) > 2} class="mb-4 grid gap-3 desk:grid-cols-2">
        <.segmented
          :for={
            {side, name, other} <- [
              {hd(@sides), "left", List.last(@sides)},
              {List.last(@sides), "right", hd(@sides)}
            ]
          }
          id={"pair-#{name}"}
          label={"Program on the #{name}"}
          value={side.key}
          name="program"
          on_pick="program"
          phx-value-side={name}
          options={
            for s <- @experiment.sides,
                s.key != other.key,
                do: %{value: s.key, label: harness_text(s.harness), harness: s.harness}
          }
        />
      </div>

      <div class="grid gap-3 desk:grid-cols-2">
        <.run_head
          :for={{side, run} <- Enum.zip(@sides, @runs)}
          id={"run-#{side.key}"}
          side={side}
          run={run}
          timed={@timed}
        />
      </div>
      <p :if={!@timed} class="mt-2 text-meta text-graphite">
        They ran on two machines, so their times are left out.
      </p>

      <.segmented
        id="pair-view"
        label="View"
        value={@view}
        name="view"
        on_pick="view"
        options={@views}
        size="sm"
        wrap
        class="my-5 desk:w-fit"
      />

      <.timeline
        :if={@view == "timeline"}
        id="pair-timeline"
        left={@left}
        right={@right}
        timed={@timed}
        sides={@sides}
      />
      <.layers :if={@view == "text"} id="pair-text" layers={@experiment.layers} sides={@sides} />
      <.timeline
        :if={@view == "calls"}
        id="pair-calls"
        left={@left}
        right={@right}
        timed={@timed}
        sides={@sides}
        only={:call}
        detail
      />
      <div :if={@view == "files"} id="pair-files" class="grid gap-3 desk:grid-cols-2">
        <.files
          :for={
            {side, run, from} <- [
              {hd(@sides), @left, 0},
              {List.last(@sides), @right, length(@left.files)}
            ]
          }
          id={"files-#{side.key}"}
          side={side}
          files={run.files}
          unknown={run[:files_unknown]}
          left_out={run[:left_out] || []}
          machine={run.machine}
          from={from}
          open={open(run.files, from, @open)}
        />
      </div>
      <.judges
        :if={@view == "judges"}
        id="pair-judges"
        judges={@judges}
        read_only={@machine != nil and @acts == nil}
        there={@machine && @acts && %{machine: @machine, logins: @acts.logins}}
        asking={@asking}
        refusal={@refusal}
        sides={@sides}
      />
    </.page>
    """
  end

  # A path opens on both sides at once, so the same file reads beside itself.
  defp open(files, from, open),
    do: for({file, i} <- Enum.with_index(files, from), file.path in open, do: i)
end
