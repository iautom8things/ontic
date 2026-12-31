defmodule Ontic.Fleet.Once do
  @moduledoc """
  An act for a linked machine that is done once, however often it is asked for
  (ontic.tools.acts_elsewhere).

  The other machine makes one id for each call and sends the same one when it tries again. The id
  is kept here before the act and its answer after it, for a week (`Ontic.Retention`). A repeat
  gets that answer. When this machine stopped in between, nobody knows whether it was done, and a
  repeat says so.
  """
  use Ontic, :schema

  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo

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
    # A repeat can come while the first one still works. It waits and answers the same.
    :global.trans(
      {{__MODULE__, instance, request}, self()},
      fn -> once(instance, request, act) end,
      [node()],
      :infinity
    )
  end

  defp once(instance, request, act) do
    row = %{
      id: Ecto.UUID.generate(version: 7),
      instance: instance,
      request: request,
      inserted_at: DateTime.utc_now()
    }

    case Repo.insert_all(__MODULE__, [row],
           on_conflict: :nothing,
           conflict_target: [:instance, :request]
         ) do
      {1, _} ->
        answer = act.()

        Repo.update_all(from(r in __MODULE__, where: r.id == ^row.id),
          set: [answer: kept(answer)]
        )

        answer

      {0, _} ->
        case Repo.get_by!(__MODULE__, instance: instance, request: request).answer do
          %{"ok" => answer} -> {:ok, answer}
          %{"error" => why} -> {:error, why}
          nil -> {:error, "This may have been done. Look before you try again."}
        end
    end
  end

  @doc "The requests from before `before`. No machine sends one of them again."
  @spec asked_before(DateTime.t()) :: Ecto.Query.t()
  def asked_before(before), do: from(r in __MODULE__, where: r.inserted_at < ^before)

  defp kept({:ok, answer}), do: %{"ok" => answer |> Jason.encode!() |> Jason.decode!()}
  defp kept({:error, why}), do: %{"error" => why}
end
