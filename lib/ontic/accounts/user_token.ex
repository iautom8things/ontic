defmodule Ontic.Accounts.UserToken do
  @moduledoc """
  A session token of a signed-in device (`Ontic.Accounts.Device`). The raw token sits in the
  signed session cookie and the remember-me cookie alone. This row holds its SHA-256, so nobody
  signs in with what the database or a backup has, and lets sign-out end it.
  A token authenticates for `session_validity_in_days/0` days from its insert;
  OnticWeb.UserAuth gives the remember-me cookie the same age
  (ontic.access.req.sixty_day_session).
  """
  use Ontic, :schema

  import Ecto.Query

  alias Ontic.Accounts.{Device, User}

  @rand_size 32
  @session_validity_in_days 60

  @type t :: %__MODULE__{}

  schema "users_tokens" do
    field :token, :binary, redact: true
    field :context, :string, default: "session"
    # False on a row that an older release wrote, until `Ontic.Accounts.Devices.settle/0`.
    field :hashed, :boolean, default: false
    field :last_seen_at, :utc_datetime_usec
    belongs_to :user, User
    belongs_to :device, Device

    timestamps(updated_at: false)
  end

  @doc "How long a session token authenticates, in days."
  @spec session_validity_in_days() :: pos_integer()
  def session_validity_in_days, do: @session_validity_in_days

  @doc "What the row holds of `token`."
  @spec hash(binary()) :: binary()
  def hash(token), do: :crypto.hash(:sha256, token)

  @doc "A fresh random token and the row that stores it for `user` on the device `device_id`."
  @spec build_session_token(User.t(), Ecto.UUID.t() | nil) :: {binary(), t()}
  def build_session_token(%User{id: user_id}, device_id \\ nil) do
    token = :crypto.strong_rand_bytes(@rand_size)

    {token,
     %__MODULE__{
       token: hash(token),
       hashed: true,
       context: "session",
       user_id: user_id,
       device_id: device_id,
       last_seen_at: if(device_id, do: DateTime.utc_now())
     }}
  end

  @doc "Finds `{user, row}` for a token that has not outlived its validity."
  @spec verify_session_token_query(binary()) :: Ecto.Query.t()
  def verify_session_token_query(token) do
    from t in by_token_query(token),
      join: user in assoc(t, :user),
      where: t.inserted_at > ago(@session_validity_in_days, "day"),
      select: {user, t}
  end

  @doc "The session token row for `token`, whatever its age."
  @spec by_token_query(binary()) :: Ecto.Query.t()
  def by_token_query(token) do
    from t in __MODULE__, where: t.token == ^hash(token) and t.context == "session"
  end
end
