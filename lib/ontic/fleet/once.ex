defmodule Ontic.Fleet.Once do
  @moduledoc """
  An act for a linked machine that is done once, however often it is asked for
  (ontic.tools.acts_elsewhere).

  The other machine makes one id for each call and sends the same one when it tries again. The id
  is kept here before the act and its answer after it, for a week. A repeat gets that answer. When
  this machine stopped in between, nobody knows whether it was done, and a repeat says so.

  An act of the owner can answer with anything a page shows, such as the code of a sign-in. So
  `private/3` keeps only its id here, for a day, and its answer in memory for two minutes
  (`Ontic.Fleet.Once.Answers`).
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [starts_with: 2]

  alias Ontic.Fleet.Once.Answers
  alias Ontic.Repo

  @kept_days 7
  @unknown {:error, "This may have been done. Look before you try again."}

  schema "peer_requests" do
    field :instance, :string
    field :request, :string
    field :answer, :map
    timestamps(updated_at: false)
  end

  @type answer :: {:ok, map()} | {:error, String.t()}

  @doc "Runs `act` for the `request` of the machine `instance`, or answers what it did before."
  @spec run(String.t(), String.t(), (-> answer())) :: answer()
  def run(instance, request, act) do
    one_at_a_time(instance, request, fn ->
      case claim(instance, request) do
        {:new, id} ->
          answer = act.()
          Repo.update_all(from(r in __MODULE__, where: r.id == ^id), set: [answer: kept(answer)])
          answer

        :known ->
          case Repo.get_by!(__MODULE__, instance: instance, request: request).answer do
            %{"ok" => answer} -> {:ok, answer}
            %{"error" => why} -> {:error, why}
            nil -> @unknown
          end
      end
    end)
  end

  @doc "As `run/3`, for an answer that no table and no log may hold."
  @spec private(String.t(), String.t(), (-> answer())) :: answer()
  def private(instance, request, act) do
    # Such an id begins with this, so that it goes after a day.
    request = "private:" <> request

    one_at_a_time(instance, request, fn ->
      case claim(instance, request) do
        {:new, _id} ->
          answer = act.()
          Answers.keep({instance, request}, answer)
          answer

        :known ->
          Answers.get({instance, request}) || @unknown
      end
    end)
  end

  # A repeat can come while the first one still works. It waits and answers the same.
  defp one_at_a_time(instance, request, fun),
    do: :global.trans({{__MODULE__, instance, request}, self()}, fun, [node()], :infinity)

  defp claim(instance, request) do
    now = DateTime.utc_now()

    Repo.delete_all(
      from r in __MODULE__,
        where:
          r.inserted_at < ^DateTime.add(now, -@kept_days, :day) or
            (starts_with(r.request, "private:") and r.inserted_at < ^DateTime.add(now, -1, :day))
    )

    row = %{
      id: Ecto.UUID.generate(version: 7),
      instance: instance,
      request: request,
      inserted_at: now
    }

    case Repo.insert_all(__MODULE__, [row],
           on_conflict: :nothing,
           conflict_target: [:instance, :request]
         ) do
      {1, _} -> {:new, row.id}
      {0, _} -> :known
    end
  end

  defp kept({:ok, answer}), do: %{"ok" => answer |> Jason.encode!() |> Jason.decode!()}
  defp kept({:error, why}), do: %{"error" => why}
end
