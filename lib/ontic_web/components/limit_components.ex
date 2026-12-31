defmodule OnticWeb.LimitComponents do
  @moduledoc """
  The fields of the workspace limits, for this machine on /settings and for a linked one on
  `OnticWeb.LinkedSettingsLive`.
  """
  use OnticWeb, :html

  alias Ontic.Settings.Schema

  @groups [
    {"concurrency", "Concurrency",
     [
       {:helper_cap, "Helpers per session before logging"},
       {:helper_max, "Maximum helpers per session"},
       {:council_max, "Maximum members per council"},
       {:thread_open_cap, "Threads opened per session before logging"},
       {:worker_cap, "Workers running at once"}
     ]},
    {"automation", "Automation",
     [
       {:watch_per_target_cap, "Watches per chat, thread or worker"},
       {:watch_daily_cap, "Watch wakes a day per chat, thread or worker"},
       {:house_daily_cap, "House model runs per day"}
     ]},
    {"storage", "Sessions and storage",
     [
       {:session_idle_minutes, "End idle sessions after (minutes)"},
       {:session_hang_minutes, "Stop unresponsive turns after (minutes)"},
       {:outbox_max_queued, "Queued messages per machine"}
     ]}
  ]

  @doc "The limits in `inputs` that differ from `values`. One that is no whole number reads `:none`."
  @spec changes(map(), %{String.t() => integer()}) :: %{String.t() => integer() | :none}
  def changes(inputs, values) do
    for {key, was} <- values,
        value = parse(inputs[key]),
        value != was,
        into: %{},
        do: {key, value}
  end

  attr :form, :any, required: true
  attr :values, :map, required: true, doc: "each limit there is, by its key"
  attr :wakes_today, :integer, required: true
  attr :error, :string, default: nil

  attr :now, :map,
    default: %{},
    doc: "the limits that changed there under what is typed here, with what they are now"

  def limit_fields(assigns) do
    assigns = assign(assigns, :groups, @groups)

    ~H"""
    <fieldset
      :for={{id, title, fields} <- @groups}
      id={"limits-#{id}"}
      class="min-w-0 border-t border-line"
    >
      <legend class="pr-2 text-meta font-semibold text-graphite">{title}</legend>
      <p :if={id == "concurrency"} class="mt-1 text-meta text-graphite">
        Ontic logs extra helpers and threads without stopping the session.
        Agents can't exceed the helper or council maximum. Council members count as helpers.
        Extra workers wait in the queue.
      </p>
      <p :if={id == "automation"} class="mt-1 text-meta text-graphite">
        Ontic logs extra watches. Repeating watches pause at the daily wake limit.
        They check again within five minutes. The count resets at local midnight.
      </p>
      <div class="mt-3 grid items-end gap-3 @sm:grid-cols-2">
        <%= for {key, label} <- fields, is_map_key(@values, Atom.to_string(key)) do %>
          <% range = Map.fetch!(Schema.limits(), Atom.to_string(key)) %>
          <div class="min-w-0">
            <.input
              field={@form[key]}
              label={label}
              type="number"
              min={range.first}
              max={range.last}
              aria-describedby={"range-#{key}"}
              required
            />
            <p id={"range-#{key}"} class="text-meta text-graphite">
              {range_words(range)}<span :if={key == :watch_daily_cap} id="wakes-today">. Most today: {@wakes_today}</span>
            </p>
            <p
              :if={now = @now[Atom.to_string(key)]}
              id={"now-#{key}"}
              class="text-meta font-semibold text-ink-2"
            >
              Changed there since, to {now}
            </p>
          </div>
        <% end %>
      </div>
    </fieldset>
    <div :if={@error} role="alert">
      <.field_error>{@error}</.field_error>
    </div>
    <.button
      id="save-limits"
      type="submit"
      intent={:secondary}
      size="sm"
      class="justify-self-start"
      phx-disable-with="Saving"
    >
      Save limits
    </.button>
    """
  end

  # A limit's range in words, never its raw integer bounds: "Up to 500",
  # or "1 or more" where only a machine caps it: Postgres's integer, or the
  # longest timer Erlang sets, in minutes.
  @machine_bounds [2_147_483_647, div(4_294_967_295, 60_000)]

  defp range_words(0.._//_), do: "0 is no limit"
  defp range_words(first..last//_) when last in @machine_bounds, do: "#{first} or more"
  defp range_words(_first..last//_), do: "Up to #{bound(last)}"

  defp bound(value), do: String.replace(Integer.to_string(value), ~r/\B(?=(\d{3})+$)/, ",")

  # What is no number is a change too, so the save refuses it.
  defp parse(input) when is_binary(input) do
    case Integer.parse(input) do
      {value, ""} -> value
      _ -> :none
    end
  end

  defp parse(_), do: :none
end
