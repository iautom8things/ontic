defmodule OnticWeb.AgentLive.Loops do
  @moduledoc """
  The standing loops of an agent, for its page here and on a linked machine: the routines and
  watches it has, and the draft in the sheet that adds a routine.
  """
  import Ecto.Query, only: [from: 2]
  import Phoenix.Component, only: [to_form: 2]

  alias Ontic.Agents.{Agent, Blueprints}
  alias Ontic.Repo
  alias Ontic.Schedules.{Cadence, Schedule}
  alias Ontic.Watches.Watch

  @events ~w(open_loop_sheet close_loop_sheet apply_loop_preset validate_loop)

  @typedoc "The draft in the sheet. `ref` tells one opening from the next."
  @type sheet :: %{
          ref: reference(),
          params: map(),
          form: Phoenix.HTML.Form.t(),
          error: String.t() | nil,
          secret?: boolean(),
          saving?: boolean()
        }

  @doc "The routines of `agent`, oldest first."
  @spec routines(Agent.t()) :: [Schedule.t()]
  def routines(agent) do
    Repo.all(
      from s in Schedule,
        where: s.agent_id == ^agent.id and is_nil(s.deleted_at),
        order_by: [asc: s.inserted_at]
    )
  end

  @doc "The watches that wake `agent` or that it made, the next to run first."
  @spec watches(Agent.t()) :: [Watch.t()]
  def watches(agent) do
    Repo.all(
      from w in Watch,
        where:
          w.status in [:active, :paused] and
            ((w.target_type == :agent and w.target_id == ^agent.id) or
               w.created_by_agent_id == ^agent.id),
        order_by: [asc: w.next_run_at, asc: w.inserted_at]
    )
  end

  @doc "The events of the sheet that save nothing, for `draft/4`."
  defguard is_draft(event) when event in @events

  @doc "The sheet after `event`. `role` is the blueprint whose suggested loops it offers."
  @spec draft(String.t(), map(), sheet() | nil, String.t() | nil) :: sheet() | nil
  def draft("open_loop_sheet", _params, _sheet, _role) do
    params = %{
      "name" => "",
      "cadence" => "weekdays",
      "weekday" => "1",
      "time" => "09:00",
      "delivery" => "own_thread",
      "prompt" => ""
    }

    put(%{ref: make_ref(), saving?: false}, params)
  end

  def draft("close_loop_sheet", _params, _sheet, _role), do: nil

  def draft("validate_loop", %{"loop" => params}, %{} = sheet, _role), do: fill(sheet, params)

  def draft("apply_loop_preset", %{"index" => index}, %{} = sheet, role) do
    with {at, ""} when at >= 0 <- Integer.parse(to_string(index)),
         %{} = preset <- role |> Blueprints.suggested_loops() |> Enum.at(at) do
      put(sheet, preset(preset))
    else
      _none -> sheet
    end
  end

  def draft(_event, _params, sheet, _role), do: sheet

  @doc "`sheet` with the fields in `params`, and without what was wrong before."
  @spec fill(sheet(), map()) :: sheet()
  def fill(sheet, params), do: put(sheet, Map.merge(sheet.params, params))

  @doc "`sheet` with why its routine was not saved."
  @spec refused(sheet(), term()) :: sheet()
  def refused(sheet, why) do
    {error, secret?} = words(why)
    %{sheet | error: error, secret?: secret?, saving?: false}
  end

  defp words({:secret, _field, text}), do: {text, true}
  defp words({:refused, text}), do: {text, false}
  defp words(%Ecto.Changeset{errors: errors}), do: errors |> texts() |> words()
  defp words({:fields, fields}), do: {Enum.map_join(fields, " ", &elem(&1, 1)), false}
  defp words(text) when is_binary(text), do: {text, false}

  defp texts(errors), do: {:fields, for({field, {text, _opts}} <- errors, do: {field, text})}

  @doc "The routine that `sheet` holds, for the agent `agent_id`."
  @spec attrs(sheet(), String.t()) :: map()
  def attrs(%{params: params}, agent_id) do
    %{
      "name" => params["name"],
      "prompt" => params["prompt"],
      "agent_id" => agent_id,
      "cron" => cron(params),
      "delivery" => params["delivery"] || "own_thread"
    }
  end

  defp put(sheet, params) do
    Map.merge(sheet, %{
      params: params,
      form: to_form(params, as: :loop),
      error: nil,
      secret?: false
    })
  end

  defp preset(preset) do
    {cadence, weekday, time} =
      case Cadence.preset(preset.cron) do
        {:weekdays, h, m} -> {"weekdays", "1", clock(h, m)}
        {:daily, h, m} -> {"daily", "1", clock(h, m)}
        {:weekly, d, h, m} -> {"weekly", Integer.to_string(d), clock(h, m)}
        {:hourly, _m} -> {"hourly", "1", "09:00"}
        :custom -> {"weekdays", "1", "09:00"}
      end

    %{
      "name" => preset.name,
      "cadence" => cadence,
      "weekday" => weekday,
      "time" => time,
      "delivery" => to_string(preset[:delivery] || :own_thread),
      "prompt" => preset.prompt
    }
  end

  defp clock(h, m), do: "#{pad(h)}:#{pad(m)}"
  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp cron(params) do
    {hour, minute} = time(params["time"])

    case params["cadence"] do
      "daily" -> Cadence.cron({:daily, hour, minute})
      "weekly" -> Cadence.cron({:weekly, weekday(params["weekday"]), hour, minute})
      "hourly" -> Cadence.cron({:hourly, 0})
      _weekdays -> Cadence.cron({:weekdays, hour, minute})
    end
  end

  defp weekday(value) do
    case Integer.parse(to_string(value)) do
      {day, ""} when day in 0..6 -> day
      _none -> 1
    end
  end

  defp time(value) do
    with "" <> _ <- value,
         [h, m] <- value |> String.trim() |> String.split(":"),
         {hour, ""} when hour in 0..23 <- Integer.parse(h),
         {minute, ""} when minute in 0..59 <- Integer.parse(m) do
      {hour, minute}
    else
      _none -> {9, 0}
    end
  end
end
