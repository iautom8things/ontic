defmodule OnticWeb.Components.WorkerMenu do
  @moduledoc """
  The context menu of a worker's card (ontic.web.shell.req.row_menus), for a worker here and for
  one on a linked machine. The page keeps what the menu offers in `ctx`, read as the menu opens.
  `ctx` names its events, so a linked worker's go to its machine as the buttons of its card do.
  """
  use OnticWeb, :html

  alias Ontic.Fleet.Remote
  alias OnticWeb.PrWatchView

  @live ~w(starting running idle waiting queued)

  @doc """
  What the menu of a linked worker offers, from its row in `workers` (`Remote.workers/1`), or nil
  when none has the card `dom`. While its machine is away only what needs no answer stands.
  """
  @spec linked([map()], String.t()) :: map() | nil
  def linked(workers, dom) do
    if worker = Enum.find(workers, &("worker-" <> &1.key == dom)), do: linked(worker)
  end

  defp linked(%{instance: instance, ref: ref, state: state} = worker) do
    acts? = not worker.down and worker[:shared?] != true
    failure = worker[:failure]

    %{
      ref: ref,
      value: %{ticket: ref, instance: instance},
      open: if(worker.session_id, do: Remote.thread_path(instance, ref)),
      diff:
        if(worker[:diff?] and not worker.down,
          do: Remote.thread_path(instance, ref) <> "?diff=1"
        ),
      pr: worker[:watch] && PrWatchView.pr_href(worker.watch),
      retry:
        cond do
          not acts? -> nil
          state == "failed" -> "remote_start_now"
          state == "ended_early" -> "remote_retry"
          true -> nil
        end,
      stop: if(acts? and state in @live, do: "remote_stop"),
      dismiss:
        if(acts? and (state == "ended_early" or (failure != nil and failure.dismiss?)),
          do: "remote_dismiss"
        )
    }
  end

  @doc "`ctx` with the card it stands on and the point that `ctx_open` sent, or nil without one."
  @spec at(map() | nil, String.t(), map()) :: map() | nil
  def at(nil, _dom, _params), do: nil

  def at(ctx, dom, params),
    do: Map.merge(ctx, %{dom: dom, x: point(params["x"]), y: point(params["y"])})

  defp point(n) when is_integer(n), do: n
  defp point(n) when is_float(n), do: round(n)
  defp point(_n), do: 0

  @doc "The menu, drawn only while it is open."
  attr :ctx, :map, required: true

  def worker_menu(assigns) do
    ~H"""
    <.context_menu
      id="workers-ctx-menu"
      label="Worker actions"
      x={@ctx.x}
      y={@ctx.y}
      close="ctx_close"
      opener={@ctx.dom}
    >
      <:item
        :if={@ctx.open}
        id="workers-ctx-open"
        icon="hero-chat-bubble-left-mini"
        navigate={@ctx.open}
      >
        Open thread
      </:item>
      <:item
        :if={@ctx.diff}
        id="workers-ctx-diff"
        icon="hero-document-text-mini"
        navigate={@ctx.diff}
      >
        Open diff
      </:item>
      <:item
        :if={@ctx.pr}
        id="workers-ctx-pr"
        icon="hero-arrow-top-right-on-square-mini"
        href={@ctx.pr}
      >
        Open PR
      </:item>
      <:item
        :if={@ctx.retry}
        id="workers-ctx-retry"
        icon="hero-arrow-path-mini"
        on_pick={JS.push(@ctx.retry, value: @ctx.value)}
      >
        Retry
      </:item>
      <:item
        id="workers-ctx-copy-ref"
        icon="hero-hashtag-mini"
        copy={@ctx.ref}
        on_pick={JS.push("shell_copied", value: %{what: "ref"})}
      >
        Copy ticket ref
      </:item>
      <:item
        :if={@ctx.stop}
        id="workers-ctx-stop"
        group={:danger}
        icon="hero-stop-mini"
        on_pick={JS.push(@ctx.stop, value: @ctx.value)}
      >
        Stop
      </:item>
      <:item
        :if={@ctx.dismiss}
        id="workers-ctx-dismiss"
        separated
        icon="hero-x-mark-mini"
        on_pick={JS.push(@ctx.dismiss, value: @ctx.value)}
      >
        Dismiss
      </:item>
    </.context_menu>
    """
  end
end
