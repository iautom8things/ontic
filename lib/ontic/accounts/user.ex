defmodule Ontic.Accounts.User do
  @moduledoc """
  The owner, Ontic's one user (ontic.access.req.single_owner). The row holds
  the email and a bcrypt hash of the password, never the password.
  """
  use Ontic, :schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  schema "users" do
    field :email, :string
    field :password, :string, virtual: true, redact: true
    field :hashed_password, :string, redact: true

    timestamps()
  end

  @doc """
  The changeset that creates the owner. The email is trimmed and lowercased.
  The password must be 12 to 72 bytes, bcrypt's limit, and leaves the
  changeset only as its hash.
  """
  @spec owner_changeset(map()) :: Ecto.Changeset.t()
  def owner_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:email, :password])
    |> update_change(:email, &normalize_email/1)
    |> validate_required([:email, :password])
    |> validate_format(:email, ~r/^[^@,;\s]+@[^@,;\s]+$/,
      message: "must have the @ sign and no spaces"
    )
    |> validate_length(:email, max: 160)
    |> validate_length(:password, min: 12, max: 72, count: :bytes)
    |> unique_constraint(:email,
      name: :users_single_owner_index,
      message: "an owner already exists"
    )
    |> hash_password()
  end

  @doc "Trims and lowercases an email, the form `users.email` holds."
  @spec normalize_email(String.t()) :: String.t()
  def normalize_email(email), do: email |> String.trim() |> String.downcase()

  defp hash_password(%Ecto.Changeset{valid?: true, changes: %{password: password}} = changeset) do
    changeset
    |> put_change(:hashed_password, Bcrypt.hash_pwd_salt(password))
    |> delete_change(:password)
  end

  defp hash_password(changeset), do: changeset

  @doc """
  Checks a password against the user's hash. With no user it still spends a
  hash's time, so the answer's timing does not say whether the email matched.
  """
  @spec valid_password?(t() | nil, String.t()) :: boolean()
  def valid_password?(%__MODULE__{hashed_password: hash}, password)
      when is_binary(hash) and is_binary(password) and byte_size(password) > 0 do
    Bcrypt.verify_pass(password, hash)
  end

  def valid_password?(_user, _password) do
    Bcrypt.no_user_verify()
    false
  end
end
