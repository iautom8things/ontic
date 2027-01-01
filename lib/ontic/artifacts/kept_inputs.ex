defmodule Ontic.Artifacts.KeptInputs do
  @moduledoc """
  What a widget or chart was drawn from, kept by Ontic (ontic.artifacts.kept_inputs).

  Antigravity empties the older calls of a long conversation, and the HTML or the rows that
  stood in such a call are then nowhere else. So `Ontic.Turns` hands the input of each part
  that a turn showed to `keep/4`, which writes it in a task of its own: the scan for secrets
  and a read of the program's store can take seconds, and no turn waits for them.

  An input is one JSON file in `Ontic.Paths.part_inputs_dir/1` of its session, readable by
  the owner alone. One over 512 KB, or one the scan did not find clean, is not kept.
  """

  require Logger

  alias Ontic.{Artifacts, Paths, Repo, Secrets}
  alias Ontic.Fleet.Copies.Unpacked
  alias Ontic.Sessions.Session

  @max_bytes 512 * 1024

  @doc """
  Keeps `input`, that of the call `call_id` of `session`. When the live session cut it, the
  whole one is read through `stored_call`, as for `Ontic.Artifacts.preview/2`.
  """
  @spec keep(Session.t(), String.t(), map(), (Session.t(), String.t() -> map() | nil)) ::
          DynamicSupervisor.on_start_child()
  def keep(session, call_id, input, stored_call) do
    Task.Supervisor.start_child(Ontic.Artifacts.KeepTasks, fn ->
      with {:error, why} <- write(session, call_id, input, stored_call) do
        Logger.warning("the input of part #{call_id} in #{session.id} is not kept: #{why}")
      end
    end)
  end

  defp write(session, call_id, input, stored_call) do
    with %{} = input when input != %{} <- whole(session, call_id, input, stored_call),
         {:ok, json} <- Jason.encode(input),
         :ok <- fits(json),
         :ok <- clean(input) do
      path = path(session.id, call_id)
      temp = path <> "." <> Ecto.UUID.generate()
      File.mkdir_p!(Path.dirname(path))
      File.chmod!(Path.dirname(path), 0o700)
      File.write!(temp, "")
      File.chmod!(temp, 0o600)
      File.write!(temp, json)
      File.rename!(temp, path)
    else
      {:error, why} when is_binary(why) -> {:error, why}
      _none -> {:error, "its call can't be read"}
    end
  end

  defp whole(session, call_id, input, stored_call) do
    if Artifacts.cut?(input) do
      # The session's own copy may be from before it knew where its program stores it.
      session = Repo.get(Session, session.id) || session
      with %{input: input} <- stored_call.(session, call_id), do: input
    else
      input
    end
  end

  defp fits(json) when byte_size(json) <= @max_bytes, do: :ok
  defp fits(_json), do: {:error, "it is over 512 KB"}

  # JSON escapes the line breaks of a text, and a key block is found by its lines.
  defp clean(input) do
    case input |> texts() |> Enum.join("\n") |> Secrets.screen() do
      :clean -> :ok
      {:found, _findings} -> {:error, "it may hold a secret"}
      {:error, _why} -> {:error, "the scan for secrets gave no answer"}
    end
  end

  defp texts(%{} = map), do: Enum.flat_map(map, fn {key, value} -> [key | texts(value)] end)
  defp texts(list) when is_list(list), do: Enum.flat_map(list, &texts/1)
  defp texts(text) when is_binary(text), do: [text]
  defp texts(_number), do: []

  @doc "The input kept of the call `call_id` of the session `session_id`, or nil."
  @spec read(String.t(), String.t()) :: map() | nil
  def read(session_id, call_id) do
    path = path(session_id, call_id)
    # That of a retired machine's session is among its copies.
    if not File.exists?(path), do: Unpacked.part(session_id, Path.basename(path), path)

    with {:ok, json} <- File.read(path),
         {:ok, %{} = input} <- Jason.decode(json) do
      input
    else
      _none -> nil
    end
  end

  # A call's id is the program's own text, so the file is named by its hash.
  defp path(session_id, call_id) do
    name = :sha256 |> :crypto.hash(call_id) |> Base.encode16(case: :lower)
    Path.join(Paths.part_inputs_dir(session_id), name <> ".json")
  end
end
