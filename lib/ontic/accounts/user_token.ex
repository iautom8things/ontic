defmodule Ontic.Accounts.UserToken do
  @moduledoc """
  A session token, one per signed-in device. The raw token sits in the signed
  session cookie and the remember-me cookie, and this row lets sign-out end it.
  A token authenticates for `session_validity_in_days/0` days from its insert;
  OnticWeb.UserAuth gives the remember-me cookie the same age
  (ontic.access.req.sixty_day_session).
  """
  use Ontic, :schema

  import Ecto.Query

  alias Ontic.Accounts.User

  @rand_size 32
  @session_validity_in_days 60

  @type t :: %__MODULE__{}

  schema "users_tokens" do
    field :token, :binary, redact: true
    field :context, :string, default: "session"
    belongs_to :user, User

    timestamps(updated_at: false)
  end

  @doc "How long a session token authenticates, in days."
  @spec session_validity_in_days() :: pos_integer()
  def session_validity_in_days, do: @session_validity_in_days

  @doc "A fresh random token and the row that stores it for `user`."
  @spec build_session_token(User.t()) :: {binary(), t()}
  def build_session_token(%User{id: user_id}) do
    token = :crypto.strong_rand_bytes(@rand_size)
    {token, %__MODULE__{token: token, context: "session", user_id: user_id}}
  end

  @doc "Finds `{user, inserted_at}` for a token that has not outlived its validity."
  @spec verify_session_token_query(binary()) :: Ecto.Query.t()
  def verify_session_token_query(token) do
    from t in by_token_query(token),
      join: user in assoc(t, :user),
      where: t.inserted_at > ago(@session_validity_in_days, "day"),
      select: {user, t.inserted_at}
  end

  @doc "The session token row for `token`, whatever its age."
  @spec by_token_query(binary()) :: Ecto.Query.t()
  def by_token_query(token) do
    from t in __MODULE__, where: t.token == ^token and t.context == "session"
  end
end
