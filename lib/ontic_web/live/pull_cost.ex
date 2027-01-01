defmodule OnticWeb.PullCost do
  @moduledoc """
  Cost in the details of a pull request: what the work on it used at API prices when it was opened
  and at its merge or now, and a line to copy (ontic.web.shell.req.pull_cost).

  It reads beside the render, as the details open and while they are open, at most every
  15 seconds. Nothing is posted anywhere. Without a price it draws nothing.
  """
  use OnticWeb, :live_component

  alias Ontic.Usage.{Pulls, Spend}
  alias OnticWeb.PullPrices

  @rest to_timeout(second: 15)

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, price: nil, pull: nil, read_at: nil)}

  @impl Phoenix.LiveComponent
  def update(%{id: id, group: group}, %{assigns: before} = socket) do
    now = System.monotonic_time(:millisecond)
    pull = {group.repo_slug, group.pr_number}
    socket = assign(socket, id: id, pull: pull, ended: ended(group))

    cond do
      pull != before.pull -> {:ok, socket |> assign(price: nil) |> read(group, now)}
      now - (before.read_at || now) >= @rest -> {:ok, read(socket, group, now)}
      socket.assigns.ended != before[:ended] -> {:ok, read(socket, group, now)}
      true -> {:ok, socket}
    end
  end

  defp read(%{assigns: %{pull: pull}} = socket, group, now) do
    if connected?(socket) do
      socket
      |> assign(read_at: now)
      |> start_async(:price, fn -> {pull, PullPrices.read([group])[group.id]} end)
    else
      socket
    end
  end

  defp ended(%{primary_watch: %{status: status}}) when status in [:merged, :closed], do: status
  defp ended(_open), do: nil

  # What stands there stays until a read has an answer.
  @impl Phoenix.LiveComponent
  def handle_async(:price, {:ok, {pull, %{} = price}}, %{assigns: %{pull: pull}} = socket),
    do: {:noreply, assign(socket, price: price)}

  def handle_async(:price, _none_or_late, socket), do: {:noreply, socket}

  @impl Phoenix.LiveComponent
  def render(%{price: nil} = assigns), do: ~H[<section id={@id} class="hidden"></section>]

  def render(%{price: price, ended: ended} = assigns) do
    opened = price.opened && Spend.dollars(price.opened)
    last = Spend.dollars(price.usd)

    word =
      case ended do
        :merged -> "At merge"
        :closed -> "At close"
        nil -> "Now"
      end

    assigns =
      assign(assigns,
        opened: opened,
        last: last,
        word: word,
        left_out: Pulls.left_out(price),
        line: line(opened, String.downcase(word), last)
      )

    ~H"""
    <section id={@id} class="grid min-w-0 gap-2 border-t border-line pt-4">
      <h4 class="text-meta font-semibold text-graphite">Cost</h4>
      <p class="text-body-sm text-ink-2 tabular-nums">
        <span :if={@opened}>
          At open <span class="font-semibold text-ink">{@opened}</span> ·
        </span>
        {@word} <span class="font-semibold text-ink">{@last}</span>
        API price
      </p>
      <p :if={@left_out} class="text-caption text-graphite">{@left_out}</p>
      <div class="-ml-2">
        <.button
          id={@id <> "-copy"}
          type="button"
          intent={:tertiary}
          size="xs"
          data-copy={@line}
        >
          <.icon name="hero-document-duplicate-micro" class="size-3.5" />
          <span data-copy-label>Copy cost line</span>
        </.button>
      </div>
    </section>
    """
  end

  defp line(nil, word, last), do: "API price: #{last} #{word}"
  defp line(opened, word, last), do: "API price: #{opened} at open, #{last} #{word}"
end
