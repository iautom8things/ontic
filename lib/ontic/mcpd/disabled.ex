defmodule Ontic.Mcpd.Disabled do
  @moduledoc "Starter installs have no remote inbox or card service."
  @behaviour Ontic.Mcpd.Client
  @disabled "External tools are disabled."

  @impl Ontic.Mcpd.Client
  def call_tool(_, _, _, _), do: {:error, @disabled}

  @impl Ontic.Mcpd.Client
  def submit(_, _, _, _, _), do: {:error, {:refused, @disabled}}

  @impl Ontic.Mcpd.Client
  def list_cards(_), do: {:error, {:failing, @disabled}}

  @impl Ontic.Mcpd.Client
  def decide(_, _), do: {:error, {:failing, @disabled}}

  @impl Ontic.Mcpd.Client
  def outcome(_, _), do: {:error, {:failing, @disabled}}

  @impl Ontic.Mcpd.Client
  def close_session(_, _, _), do: {:error, {:failing, @disabled}}

  @impl Ontic.Mcpd.Client
  def reconcile_sessions(_, _), do: {:error, {:failing, @disabled}}

  @impl Ontic.Mcpd.Client
  def events_probe(_), do: {:error, {:failing, @disabled}}

  @impl Ontic.Mcpd.Client
  def events_read(_, _), do: {:error, {:failing, @disabled}}
end
