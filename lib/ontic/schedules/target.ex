defmodule Ontic.Schedules.Target do
  @moduledoc """
  Where a routine's message lands (ontic.schedules.req.tick): its agent's main chat,
  or the routine's own thread, made at the first message and again after it was
  archived. Prompt routines and command routines share it.
  """
  alias Ontic.CommandRoutines.Routine
  alias Ontic.Schedules.Schedule

  @doc "The target of a routine with an agent."
  @spec fetch(Schedule.t() | Routine.t()) :: {:ok, Ontic.Watches.target()} | {:error, term()}
  def fetch(%{delivery: :main_chat, agent_id: agent_id}), do: {:ok, {:agent, agent_id}}
  def fetch(%{delivery: :own_thread, thread_id: nil}), do: {:error, :no_thread}
  def fetch(%{delivery: :own_thread, thread_id: thread_id}), do: {:ok, {:thread, thread_id}}
end
