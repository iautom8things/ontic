defmodule OnticWeb.SweepComponents do
  @moduledoc """
  The card on Home for a change that a sweep proved (ontic.evals_sweeps.card):
  the part that would go, what each task counted, and Save or Skip. Its events
  are `att_settle` and `att_deny`, which `OnticWeb.ThreadLive.Home` handles.
  """
  use OnticWeb, :html

  import OnticWeb.Components.CardChat, only: [card_chat: 1]
  import OnticWeb.ObjectComponents, only: [object_title: 1, row_who: 1]
  import OnticWeb.ShellComponents, only: [lamp: 1]

  attr :row, :any, required: true
  attr :fold, :any, default: nil
  attr :chat, :map, default: nil, doc: "what card_chat/1 asks about"

  def change_card(assigns) do
    assigns = assign(assigns, id: "object-" <> assigns.row.id, w: assigns.row.data.waiting)

    ~H"""
    <.object_card id={@id} raised data-kind={@row.kind}>
      <:mark><.row_who who={@row.who} /></:mark>
      <:title><.object_title id={@id} row={@row} fold={@fold} /></:title>
      <:lamp>
        <.lamp kind="turn">Your call</.lamp>
      </:lamp>
      <:body>
        <.counts id={@id} w={@w} />
      </:body>
      <:chat :if={@chat}><.card_chat id={@id} chat={@chat} class="-mx-4" /></:chat>
      <:actions
        :if={not @w.changed?}
        id={@id <> "-save"}
        type="button"
        intent={:primary}
        phx-click="att_settle"
        phx-value-row={@row.id}
        phx-disable-with="Saving"
      >
        Save as v{@w.version + 1}
      </:actions>
      <:actions
        id={@id <> "-skip"}
        type="button"
        intent={:secondary}
        phx-click="att_deny"
        phx-value-row={@row.id}
      >
        Skip
      </:actions>
      <:actions id={@id <> "-agent"} intent={:tertiary} navigate={@row.data.path}>
        Open the agent
      </:actions>
    </.object_card>
    """
  end

  @doc "The part that would go and the counts without it, also for the card of a linked machine."
  attr :id, :string, required: true
  attr :w, :map, required: true
  attr :base, :string, default: "/evals", doc: "the address its experiments stand under"

  def counts(assigns) do
    ~H"""
    <p
      id={@id <> "-part"}
      class="flex gap-2 rounded-sm bg-well px-3 py-2 text-body-sm text-stuck-ink wrap-anywhere"
    >
      <span aria-hidden="true">−</span><span class="sr-only">Would go: </span><span class="min-w-0 whitespace-pre-line">{@w.part}</span>
    </p>
    <table id={@id <> "-counts"} class="mt-3 w-full text-body-sm tabular-nums">
      <thead class="text-meta text-graphite">
        <tr>
          <th class="py-1 pr-3 text-left font-normal">Came out right</th>
          <th class="px-3 py-1 text-right font-normal">Today</th>
          <th class="py-1 pl-3 text-right font-normal">Without it</th>
        </tr>
      </thead>
      <tbody>
        <tr :for={task <- @w.tasks} class="border-t border-line">
          <th class="py-1.5 pr-3 text-left font-normal">
            <.link
              :if={id = Map.get(task.verdict, :experiment_id)}
              navigate={"#{@base}/#{id}"}
              class="underline decoration-line-strong underline-offset-2 hover:text-ink"
            >
              {task.name}
            </.link>
            <span :if={!Map.get(task.verdict, :experiment_id)}>{task.name}</span>
          </th>
          <td class="px-3 py-1.5 text-right whitespace-nowrap">
            {task.verdict.today_passed} of {task.verdict.today_runs}
          </td>
          <td class="py-1.5 pl-3 text-right font-semibold whitespace-nowrap">
            {task.verdict.changed_passed} of {task.verdict.changed_runs}
          </td>
        </tr>
      </tbody>
    </table>
    <p class="mt-2 text-meta text-graphite">
      Two rounds agree. These are the counts of the second. {safe(@w.tasks)}{could_hide(@w.tasks)}
    </p>
    <p :if={@w.changed?} id={@id <> "-changed"} class="mt-2 text-body-sm">
      The instructions changed since this was tested, so it can't be saved.
    </p>
    """
  end

  defp safe(tasks) do
    case tasks |> Enum.map(& &1.safe_runs) |> Enum.sum() do
      0 -> ""
      n -> "Nothing broke in #{n} safety runs. "
    end
  end

  defp could_hide(tasks) do
    # A linked machine sends the points only where it saw no difference.
    case for %{verdict: %{could_hide: n} = verdict} when n != nil <- tasks,
             Map.get(verdict, :verdict, :no_difference_seen) == :no_difference_seen,
             do: n do
      [] -> ""
      points -> "A difference of up to #{Enum.max(points)} points could still hide."
    end
  end
end
