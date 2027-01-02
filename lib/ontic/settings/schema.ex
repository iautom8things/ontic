defmodule Ontic.Settings.Schema do
  @moduledoc "Closed vocabulary for edits. The private map carries host metadata and limits added after the first release."
  @limits %{
    "helper_cap" => 1..2_147_483_647,
    "helper_max" => 1..2_147_483_647,
    "council_max" => 2..2_147_483_647,
    "thread_open_cap" => 1..2_147_483_647,
    "worker_cap" => 1..2_147_483_647,
    "watch_per_target_cap" => 1..2_147_483_647,
    # 0 is no limit.
    "watch_daily_cap" => 0..2_147_483_647,
    "house_daily_cap" => 1..2_147_483_647,
    "session_idle_minutes" => 1..div(4_294_967_295, 60_000),
    "session_hang_minutes" => 1..div(4_294_967_295, 60_000),
    "outbox_max_queued" => 1..2_147_483_647
  }
  @defaults %{
    "helper_cap" => 20,
    "helper_max" => 200,
    "council_max" => 20,
    "thread_open_cap" => 25,
    "worker_cap" => 8,
    "watch_per_target_cap" => 100,
    "watch_daily_cap" => 0,
    "house_daily_cap" => 500,
    "session_idle_minutes" => 60,
    "session_hang_minutes" => 20,
    "outbox_max_queued" => 100,
    "permission" => "ask",
    "sandbox" => true,
    "domains" => ["personal"],
    "default_domain_focus" => "personal",
    "enabled_harnesses" => ~w(claude codex antigravity grok),
    "harnesses" => %{},
    "shortcuts" => %{},
    "terminals" => true,
    # Nil until the owner used the switch, and then the instance file says it.
    "temporary" => nil,
    # Nil until the owner picked how agents run.
    "safety_preset" => nil,
    "ask_first_starts_free" => true,
    "new_links_allowed" => true,
    "setup_pages_here" => true,
    "linked_facts_confirmed" => true,
    "tailnet_opt_in" => false
  }

  def defaults do
    if Ontic.Instances.starter?(), do: %{@defaults | "house_daily_cap" => 50}, else: @defaults
  end

  # Existing revisions and pending helper approvals use the original name.
  def canonical("helper_limit"), do: "helper_cap"
  def canonical(key), do: key

  def normalize(%{"helper_limit" => old} = values),
    do: values |> Map.delete("helper_limit") |> Map.put_new("helper_cap", old)

  def normalize(values), do: values

  # Release 7074a0bac validates every public key but carries private metadata
  # through edits. It can still read and change helper_limit after rollback.
  @new_limits [
    "harnesses",
    "shortcuts",
    "terminals",
    "safety_preset",
    "ask_first_starts_free",
    "new_links_allowed",
    "setup_pages_here",
    "linked_facts_confirmed",
    "temporary" | Map.keys(@limits) -- ["helper_cap"]
  ]

  def decode(values) do
    limits = get_in(values, ["private", "limits"]) || %{}
    Map.merge(Map.take(limits, @new_limits), normalize(values))
  end

  def encode(values) do
    {limits, base} = Map.split(normalize(values), @new_limits)

    base =
      case Map.pop(base, "helper_cap") do
        {nil, rest} -> rest
        {value, rest} -> Map.put(rest, "helper_limit", value)
      end

    if limits == %{} do
      base
    else
      private = Map.get(base, "private", %{})
      Map.put(base, "private", Map.update(private, "limits", limits, &Map.merge(&1, limits)))
    end
  end

  def limits, do: @limits
  def limit?(key, value), do: is_integer(value) and value in Map.get(@limits, canonical(key), [])

  def validate(scope, values) when is_map(values) and not is_struct(values) do
    valid =
      Enum.all?(values, fn {key, value} ->
        valid?(scope, key, value)
      end)

    if valid and compatible?(values), do: :ok, else: {:error, :invalid_settings}
  end

  def validate(_, _), do: {:error, :invalid_settings}

  def valid?(scope, key, value) do
    (scope == "workspace" or key in ["permission", "sandbox"]) and valid?(key, value)
  end

  defp compatible?(values) do
    effective = Map.merge(@defaults, values)
    focus = effective["default_domain_focus"]
    focus == "all" or focus in effective["domains"]
  end

  defp valid?("permission", value), do: value in ["ask", "run_free"]
  defp valid?("sandbox", value), do: is_boolean(value)
  defp valid?("tailnet_opt_in", value), do: is_boolean(value)
  # The switch of `Ontic.Terminals`.
  defp valid?("terminals", value), do: is_boolean(value)
  # How the owner set this machine up: a preset, or the switch of `Ontic.Safety.AskFirst` alone.
  defp valid?("safety_preset", value), do: value in ~w(by_hand locked standard open)
  # The switches of `Ontic.Safety.Switches`.
  defp valid?("ask_first_starts_free", value), do: is_boolean(value)
  defp valid?("new_links_allowed", value), do: is_boolean(value)
  defp valid?("setup_pages_here", value), do: is_boolean(value)
  defp valid?("linked_facts_confirmed", value), do: is_boolean(value)
  # The switch of `Ontic.Fleet.Copies`.
  defp valid?("temporary", value), do: is_boolean(value)
  defp valid?("default_domain_focus", value), do: value in ~w(all personal work)
  defp valid?("domains", value), do: subset?(value, ~w(personal work))
  defp valid?("enabled_harnesses", value), do: subset?(value, @defaults["enabled_harnesses"])

  # The owner's word on each program: `Ontic.Instances.Harnesses`.
  defp valid?("harnesses", value) do
    is_map(value) and
      Enum.all?(value, fn {harness, word} ->
        harness in @defaults["enabled_harnesses"] and word in ~w(on off)
      end)
  end

  # `OnticWeb.Shortcuts` checks a key before it saves it, and reads past one it does not know, so
  # a key of a newer release never blocks another setting after a rollback.
  defp valid?("shortcuts", value), do: is_map(value)

  defp valid?(key, value), do: limit?(key, value)

  defp subset?(values, allowed) do
    is_list(values) and values != [] and Enum.uniq(values) == values and
      Enum.all?(values, &(&1 in allowed))
  end
end
