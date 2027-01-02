defmodule Ontic.Accounts do
  @moduledoc """
  The owner, setup claim codes, and the owner's sessions (ontic.access).

  Ontic has exactly one user. `create_owner/1` and `claim_owner/3` serialize
  under a transaction advisory lock backed by the `users_single_owner_index`
  unique index, and both refuse while an owner exists. On fresh installs,
  `issue_setup_claim/1` writes a 10-minute single-use claim digest so the owner
  can claim the instance over local loopback (`OnticWeb.SetupLive`) without
  manual `ontic eval` commands. There is no registration, email change,
  password reset or magic link, and sign-in itself keeps no rate limit or
  lockout (ontic.access.req.no_lockout).
  """

  import Ecto.Query, warn: false

  alias Ontic.Accounts.{Devices, SetupClaim, User, UserToken}
  alias Ontic.{Repo, Settings}
  alias Ontic.Safety.Presets

  @owner_lock "accounts:owner"

  @doc "The owner, or nil before the owner has been created."
  @spec owner() :: User.t() | nil
  def owner, do: Repo.one(from u in User, order_by: u.inserted_at, limit: 1)

  @doc "Whether an owner row exists."
  @spec owner_exists?() :: boolean()
  def owner_exists?, do: Repo.exists?(User)

  @doc """
  Creates the owner from `%{email: ..., password: ...}` under a transaction
  advisory lock and consumes any pending setup claims in the same transaction.
  While an owner exists it returns `{:error, :owner_exists}` and inserts nothing.
  """
  @spec create_owner(map()) :: {:ok, User.t()} | {:error, :owner_exists | Ecto.Changeset.t()}
  def create_owner(attrs) when is_map(attrs) do
    case Repo.transaction(fn ->
           Repo.advisory_lock!(@owner_lock)
           now = DateTime.utc_now()

           if Repo.exists?(User) do
             Repo.rollback(:owner_exists)
           else
             case attrs |> User.owner_changeset() |> Repo.insert() do
               {:ok, user} ->
                 consume_open_claims!(now)
                 user

               {:error, changeset} ->
                 if single_owner_conflict?(changeset) do
                   Repo.rollback(:owner_exists)
                 else
                   Repo.rollback(changeset)
                 end
             end
           end
         end) do
      {:ok, user} -> {:ok, user}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The owner of a branch's preview, made on first use. Nobody can sign in with a
  password there: the stored hash is of random bytes that are thrown away, and
  `OnticWeb.PreviewSessionController` signs the reader in.
  """
  @spec preview_owner() :: User.t()
  def preview_owner do
    owner() ||
      %User{email: "owner@preview.test"}
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.put_change(:hashed_password, nobody_knows())
      |> Repo.insert!()
  end

  defp nobody_knows, do: Bcrypt.hash_pwd_salt(Base.encode64(:crypto.strong_rand_bytes(24)))

  @doc """
  Issues a fresh single-use setup claim code (10-minute expiry by default),
  invalidating any prior unconsumed claim atomically. Stores only the SHA-256
  digest and returns the raw code once for local stdout display.

  Refuses with `{:error, :owner_exists}` when an owner already exists.
  """
  @spec issue_setup_claim(keyword()) ::
          {:ok, %{code: String.t(), expires_at: DateTime.t(), max_attempts: pos_integer()}}
          | {:error, :owner_exists}
  def issue_setup_claim(opts \\ []) do
    case Repo.transaction(fn ->
           Repo.advisory_lock!(@owner_lock)
           now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

           if Repo.exists?(User) do
             Repo.rollback(:owner_exists)
           else
             consume_open_claims!(now)
             {code, claim} = SetupClaim.build(Keyword.put_new(opts, :now, now))
             inserted = Repo.insert!(claim)

             %{
               code: code,
               expires_at: inserted.expires_at,
               max_attempts: inserted.max_attempts
             }
           end
         end) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Read-only status of the latest unconsumed setup claim for `/setup` rendering.
  Never returns any token or digest material.
  """
  @spec setup_claim_status(keyword()) ::
          :owner_exists
          | :none
          | :expired
          | :exhausted
          | {:active, %{expires_at: DateTime.t(), attempts_left: pos_integer()}}
  def setup_claim_status(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    if Repo.exists?(User) do
      :owner_exists
    else
      case latest_open_claim_query() |> Repo.one() do
        nil ->
          :none

        claim ->
          cond do
            SetupClaim.expired?(claim, now) ->
              :expired

            SetupClaim.exhausted?(claim) ->
              :exhausted

            true ->
              {:active,
               %{
                 expires_at: claim.expires_at,
                 attempts_left: max(claim.max_attempts - claim.attempts, 0)
               }}
          end
      end
    end
  end

  @doc """
  Atomically verifies the setup claim code, creates the single owner, and
  consumes the claim inside one transaction under a transaction advisory lock.

  Failed non-empty code guesses persist their attempt increment and lock the
  claim after `max_attempts`. Invalid email/password changesets roll back
  without consuming a valid claim code so the owner can fix a typo.

  `:preset` is how agents work on this machine, "standard" or "locked". Its switches
  are saved in the same transaction (`Ontic.Safety.Presets.at_claim/1`). Without it
  no setting is saved, and the machine has what a fresh install has.
  """
  @spec claim_owner(String.t(), map(), keyword()) ::
          {:ok, User.t()}
          | {:error,
             :owner_exists
             | :no_active_claim
             | :claim_expired
             | :too_many_attempts
             | :empty_code
             | :unknown_preset
             | {:invalid_code, non_neg_integer()}
             | Ecto.Changeset.t()}
  def claim_owner(code, user_attrs, opts \\ []) when is_map(user_attrs) do
    with {:ok, settings} <- Presets.at_claim(opts[:preset]),
         do: claim_owner(code, user_attrs, settings, opts)
  end

  defp claim_owner(code, user_attrs, settings, opts) do
    if SetupClaim.normalize_code(code) == "" do
      if Repo.exists?(User), do: {:error, :owner_exists}, else: {:error, :empty_code}
    else
      case Repo.transaction(fn ->
             Repo.advisory_lock!(@owner_lock)
             now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

             cond do
               Repo.exists?(User) ->
                 Repo.rollback(:owner_exists)

               true ->
                 claim_locked(code, user_attrs, settings, now)
             end
           end) do
        {:ok, {:claimed, user}} ->
          {:ok, user}

        {:ok, {:wrong_code, remaining}} when remaining <= 0 ->
          {:error, :too_many_attempts}

        {:ok, {:wrong_code, remaining}} ->
          {:error, {:invalid_code, remaining}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp claim_locked(code, user_attrs, settings, now) do
    case latest_open_claim_query() |> lock("FOR UPDATE") |> Repo.one() do
      nil ->
        Repo.rollback(:no_active_claim)

      claim ->
        cond do
          SetupClaim.expired?(claim, now) ->
            Repo.rollback(:claim_expired)

          SetupClaim.exhausted?(claim) ->
            Repo.rollback(:too_many_attempts)

          not SetupClaim.verify_code?(claim, code) ->
            next_attempts = claim.attempts + 1

            claim
            |> Ecto.Changeset.change(
              attempts: next_attempts,
              last_attempt_at: now,
              updated_at: now
            )
            |> Repo.update!()

            {:wrong_code, max(claim.max_attempts - next_attempts, 0)}

          true ->
            case user_attrs |> User.owner_changeset() |> Repo.insert() do
              {:ok, user} ->
                consume_open_claims!(now)
                Settings.put_within!(:owner, settings)
                {:claimed, user}

              {:error, changeset} ->
                if single_owner_conflict?(changeset) do
                  Repo.rollback(:owner_exists)
                else
                  Repo.rollback(changeset)
                end
            end
        end
    end
  end

  defp latest_open_claim_query do
    from c in SetupClaim,
      where: is_nil(c.consumed_at),
      order_by: [desc: c.inserted_at],
      limit: 1
  end

  defp consume_open_claims!(now) do
    from(c in SetupClaim, where: is_nil(c.consumed_at))
    |> Repo.update_all(set: [consumed_at: now, updated_at: now])
  end

  defp single_owner_conflict?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn {_field, {_msg, opts}} ->
      opts[:constraint] == :unique and opts[:constraint_name] == "users_single_owner_index"
    end)
  end

  @doc "The user with this email and password, or nil."
  @spec get_user_by_email_and_password(String.t(), String.t()) :: User.t() | nil
  def get_user_by_email_and_password(email, password)
      when is_binary(email) and is_binary(password) do
    user = Repo.get_by(User, email: User.normalize_email(email))
    if User.valid_password?(user, password), do: user
  end

  ## Session

  @doc """
  Stores a new session token for `user` and returns the raw token. A browser that swaps its token
  names its device. A new one gets a device with its first page (`Ontic.Accounts.Devices.meet/2`).
  """
  @spec generate_user_session_token(User.t(), Ecto.UUID.t() | nil) :: binary()
  def generate_user_session_token(%User{} = user, device_id \\ nil) do
    {token, user_token} = UserToken.build_session_token(user, device_id)
    Repo.insert!(user_token)
    token
  end

  @doc """
  `{user, row}` for a session token that still authenticates,
  or nil for an unknown or expired one.
  """
  @spec get_user_by_session_token(binary()) :: {User.t(), UserToken.t()} | nil
  def get_user_by_session_token(token) when is_binary(token) do
    token |> UserToken.verify_session_token_query() |> Repo.one()
  end

  @doc "Ends a session token with its device, so the cookies that carry it stop authenticating."
  @spec delete_user_session_token(binary()) :: :ok
  def delete_user_session_token(token) when is_binary(token), do: Devices.sign_out(token)
end
