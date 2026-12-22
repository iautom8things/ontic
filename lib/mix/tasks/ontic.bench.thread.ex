defmodule Mix.Tasks.Ontic.Bench.Thread do
  use Mix.Task

  alias Ontic.Agents.Agent
  alias Ontic.Context.Since
  alias Ontic.Harness.History.Claude
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias OnticWeb.{Markdown, ThreadLive.Entries}

  @shortdoc "Compare full and windowed Claude thread history"
  @moduledoc """
  Run `mix ontic.bench.thread <session>` against a local Claude session record.
  Reports alternating A/B medians for reading, folding, parsing prose and looking up a stored call,
  alongside disk bytes and serialized entry bytes. It prints no conversation
  text. Entry bytes measure the input to rendering, independently of the
  LiveView WebSocket's framing and compression.
  """

  @impl Mix.Task
  def run([id]) do
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Repo.start_link()

    session =
      with {:ok, uuid} <- Ecto.UUID.cast(id),
           %Session{harness: :claude, pointer: %{} = pointer} = session <- Repo.get(Session, uuid),
           {:ok, path} <- Claude.locate(pointer) do
        {session, path}
      else
        _ -> Mix.raise("Expected a local Claude session with a readable conversation.")
      end

    {session, path} = session
    bytes = File.stat!(path).size
    agent = session.agent_id && Repo.get(Agent, session.agent_id)
    from = agent && Since.last_visit(agent)
    {:ok, page} = Claude.window(session.pointer, nil, from)

    call_id =
      Enum.find_value(page.messages, fn
        %{tools: [tool | _]} -> tool.call_id
        _message -> nil
      end)

    samples =
      for round <- 0..8, mode <- order(round), reduce: %{full: [], window: []} do
        samples ->
          result = sample(session.pointer, mode, bytes, from, call_id)
          Map.update!(samples, mode, &[result | &1])
      end

    Enum.each([:full, :window], fn mode ->
      medians = for {key, _} <- hd(samples[mode]), do: "#{key}=#{median(samples[mode], key)}"
      Mix.shell().info("#{mode} #{Enum.join(medians, " ")}")
    end)
  end

  def run(_args), do: Mix.raise("Usage: mix ontic.bench.thread <session>")

  defp order(round) when rem(round, 2) == 0, do: [:full, :window]
  defp order(_round), do: [:window, :full]

  @doc false
  def sample(pointer, mode, file_bytes, from, call_id \\ nil) do
    {read_us, {messages, bytes}} =
      timed(fn ->
        case mode do
          :full ->
            {:ok, messages} = Claude.read(pointer)
            {messages, file_bytes}

          :window ->
            {:ok, page} = Claude.window(pointer, nil, from)
            {page.messages, page.bytes}
        end
      end)

    {fold_us, {entries, _state}} = timed(fn -> Entries.reattach(messages, [], nil) end)

    {markdown_us, _} =
      timed(fn ->
        for %{type: :agent, text: text} <- entries do
          Markdown.parts(text, open: false)
        end
      end)

    sample = %{
      read_us: read_us,
      fold_us: fold_us,
      markdown_us: markdown_us,
      read_bytes: bytes,
      entry_bytes: :erlang.external_size(entries),
      entries: length(entries)
    }

    case lookup_us(pointer, mode, messages, read_us, call_id) do
      nil -> sample
      us -> Map.put(sample, :lookup_us, us)
    end
  end

  defp lookup_us(_pointer, _mode, _messages, _read_us, nil), do: nil

  defp lookup_us(pointer, :window, _messages, _read_us, id),
    do: elem(timed(fn -> Claude.call(pointer, id) end), 0)

  defp lookup_us(_pointer, :full, messages, read_us, id) do
    {find_us, _call} =
      timed(fn ->
        Enum.find_value(messages, &Enum.find(&1.tools, fn tool -> tool.call_id == id end))
      end)

    read_us + find_us
  end

  defp timed(fun) do
    started = System.monotonic_time()
    result = fun.()
    {System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond), result}
  end

  defp median(samples, key),
    do: samples |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sort() |> Enum.at(4)
end
