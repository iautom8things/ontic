defmodule Ontic.Accounts.SetupClaim do
  @moduledoc """
  Short-lived, single-use setup claim issued by `Ontic.Bootstrap` /
  `Ontic.Release.bootstrap_claim/0` so a fresh install can claim its single
  owner over local loopback (ontic.access.req.loopback_owner_claim).

  Only the SHA-256 digest of the normalized claim code is stored; the raw code
  is printed once to local stdout and never written to the database, logs,
  URLs, or agent tools.
  """
  use Ontic, :schema

  @ttl_seconds 600
  @default_max_attempts 5
  @code_length 20
  # Crockford Base32 (32 characters, 5 bits per char -> 100 bits of entropy).
  @alphabet "0123456789ABCDEFGHJKMNPQRSTVWXYZ"

  @type t :: %__MODULE__{}

  schema "setup_claims" do
    field :token_digest, :binary, redact: true
    field :expires_at, :utc_datetime_usec
    field :consumed_at, :utc_datetime_usec
    field :attempts, :integer, default: 0
    field :max_attempts, :integer, default: @default_max_attempts
    field :last_attempt_at, :utc_datetime_usec

    timestamps()
  end

  @doc "Default validity window in seconds (10 minutes)."
  @spec ttl_seconds() :: pos_integer()
  def ttl_seconds, do: @ttl_seconds

  @doc "Default maximum failed verification attempts before the claim locks."
  @spec default_max_attempts() :: pos_integer()
  def default_max_attempts, do: @default_max_attempts

  @doc """
  Generates a 100-bit Crockford Base32 claim code formatted as four 5-character
  groups (`XXXXX-XXXXX-XXXXX-XXXXX`).
  """
  @spec generate_code() :: String.t()
  def generate_code do
    # 256 is an exact multiple of 32, so rem(byte, 32) is strictly uniform.
    :crypto.strong_rand_bytes(@code_length)
    |> :binary.bin_to_list()
    |> Enum.map(&binary_part(@alphabet, rem(&1, 32), 1))
    |> Enum.chunk_every(5)
    |> Enum.map_join("-", &Enum.join/1)
  end

  @doc """
  Normalizes human-entered claim codes: strips spaces and hyphens, uppercases,
  and maps Crockford lookalikes (`O` -> `0`, `I`/`L` -> `1`).
  """
  @spec normalize_code(term()) :: String.t()
  def normalize_code(code) when is_binary(code) do
    code
    |> String.upcase()
    |> String.replace(~r/[\s-]+/, "")
    |> String.replace("O", "0")
    |> String.replace(["I", "L"], "1")
  end

  def normalize_code(_), do: ""

  @doc "SHA-256 digest of the normalized claim code."
  @spec digest(term()) :: binary()
  def digest(code), do: :crypto.hash(:sha256, normalize_code(code))

  @doc """
  Builds a fresh claim code and its persisted `%SetupClaim{}` struct holding
  only the SHA-256 digest.
  """
  @spec build(keyword()) :: {String.t(), t()}
  def build(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    ttl = Keyword.get(opts, :ttl_seconds, @ttl_seconds)
    max_attempts = Keyword.get(opts, :max_attempts, @default_max_attempts)

    unless is_integer(ttl) and ttl > 0 do
      raise ArgumentError, "ttl_seconds must be a positive integer, got: #{inspect(ttl)}"
    end

    unless is_integer(max_attempts) and max_attempts > 0 do
      raise ArgumentError,
            "max_attempts must be a positive integer, got: #{inspect(max_attempts)}"
    end

    code = generate_code()

    claim = %__MODULE__{
      token_digest: digest(code),
      expires_at: DateTime.add(now, ttl, :second),
      attempts: 0,
      max_attempts: max_attempts,
      inserted_at: now,
      updated_at: now
    }

    {code, claim}
  end

  @doc "Constant-time verification of a raw claim code against the stored digest."
  @spec verify_code?(t(), term()) :: boolean()
  def verify_code?(%__MODULE__{token_digest: stored}, raw_code)
      when is_binary(stored) and is_binary(raw_code) do
    normalized = normalize_code(raw_code)

    if normalized == "" do
      false
    else
      Plug.Crypto.secure_compare(:crypto.hash(:sha256, normalized), stored)
    end
  end

  def verify_code?(_claim, _raw_code), do: false

  @doc "Whether the claim has reached or passed its expiry timestamp."
  @spec expired?(t(), DateTime.t()) :: boolean()
  def expired?(%__MODULE__{expires_at: expires_at}, now \\ DateTime.utc_now()) do
    DateTime.compare(now, expires_at) != :lt
  end

  @doc "Whether the claim has reached its maximum failed attempts."
  @spec exhausted?(t()) :: boolean()
  def exhausted?(%__MODULE__{attempts: attempts, max_attempts: max_attempts}) do
    attempts >= max_attempts
  end
end
