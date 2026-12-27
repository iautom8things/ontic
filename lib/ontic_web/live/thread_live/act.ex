defmodule OnticWeb.ThreadLive.Act do
  @moduledoc """
  What the owner's taps do to a thread's record, on the machine that runs the thread
  (ontic.web.threads.req.thread_acts).

  Both thread pages ask for an act by name. `OnticWeb.ThreadLive` runs it here.
  `OnticWeb.ThreadLive.Remote` sends it over the link, where
  `OnticWeb.Peer.OperatorController` runs it with the same words. An act this machine
  does not know answers `:unknown`, which a newer machine reads as an older Ontic.
  """

  alias Ontic.Threads
  alias Ontic.Threads.Thread, as: Record
  alias OnticWeb.Live.Shell

  @type answer :: {:ok, Record.t()} | {:error, String.t()} | :unknown

  @doc "Runs act `name` on the thread of `record`, and tells every page and rail that shows it."
  @spec run(Record.t() | nil, String.t(), map()) :: answer()
  def run(%Record{id: id}, name, params) do
    # The page may hold an older copy than the one another page saved.
    case Threads.get(id) do
      %Record{} = record -> record |> act(name, params) |> told()
      nil -> {:error, "This thread is gone."}
    end
  end

  def run(nil, _name, _params), do: {:error, "This thread cannot do that."}

  defp act(record, "rename", %{"title" => title} = params) do
    attrs = params |> Map.take(["description"]) |> Map.put("title", title)

    with {:error, _reason} <- Threads.update(record, attrs, by: :owner) do
      {:error,
       "Ontic could not rename this thread. Keep the description to #{Record.description_max()}."}
    end
  end

  defp act(record, "suggest_name", _params) do
    case Ontic.House.name_thread(record, force: true) do
      {:ok, named} -> {:ok, named}
      {:error, why} when is_binary(why) -> {:error, "No name suggested. " <> why}
      _none -> {:error, "No name suggested. Try again later."}
    end
  end

  defp act(record, "restore_name", params),
    do: Threads.restore_title(record, params["title"], params["source"])

  defp act(record, "settle", _params), do: Threads.settle(record)
  defp act(record, "unsettle", _params), do: Threads.unsettle(record)
  defp act(record, "wake", _params), do: Threads.wake(record)

  defp act(record, "snooze", params) do
    with {:ok, until} <- until(params),
         {:ok, record} <- Threads.snooze(record, until) do
      {:ok, record}
    else
      :error -> {:error, "Pick a day and time to snooze this thread."}
      {:error, :past} -> {:error, "Pick a time still ahead to snooze this thread."}
    end
  end

  defp act(record, "archive", _params), do: Threads.archive(record)
  defp act(record, "unarchive", _params), do: Threads.unarchive(record)
  defp act(_record, _name, _params), do: :unknown

  # Another machine names the moment, since "tomorrow at 9" is by the clock the owner reads.
  defp until(%{"at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, until, _offset} -> {:ok, until}
      _other -> :error
    end
  end

  defp until(params), do: Threads.snooze_until(params["pick"] || params["until"] || "")

  defp told({:ok, record} = done) do
    Shell.moved(record)
    done
  end

  defp told({:error, why} = refused) when is_binary(why), do: refused
  defp told({:error, _reason}), do: {:error, "Ontic could not save that. Try again."}
  defp told(:unknown), do: :unknown

  @doc "What the other machine's page draws of the record."
  @spec json(Record.t() | nil) :: map() | nil
  def json(nil), do: nil

  def json(record),
    do:
      Map.new(
        ~w(id title title_source description settled_at snoozed_until archived_at)a,
        &{to_string(&1), Map.get(record, &1)}
      )
end
