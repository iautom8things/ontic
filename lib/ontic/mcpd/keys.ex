defmodule Ontic.Mcpd.Keys do
  @moduledoc """
  Reads the client token and derives the mcpd API bearer, BEAM credential
  and session signing key from ontic.key. A stat-validated cache stores
  the client token and derived credentials. It never stores raw key bytes.
  """

  @table __MODULE__
  @label "mcpd ontic bearer v1"
  @beam_label "mcpd ontic beam v1"
  @session_label "mcpd ontic session v1"

  @doc false
  def init do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ok
  end

  @doc false
  def nonce, do: encode(:crypto.strong_rand_bytes(9))

  @doc "mcpd's config dir."
  @spec dir(keyword()) :: Path.t()
  def dir(opts \\ []) do
    Keyword.get_lazy(opts, :dir, fn ->
      Keyword.get_lazy(Ontic.Env.get(Ontic.Mcpd, []), :dir, fn ->
        Path.join(Path.dirname(Ontic.Paths.config_dir()), "mcpd")
      end)
    end)
  end

  @doc "The client token's file."
  @spec token_path(keyword()) :: Path.t()
  def token_path(opts \\ []), do: Path.join(dir(opts), "token")

  @doc "The file Ontic's bearer derives from."
  @spec key_path(keyword()) :: Path.t()
  def key_path(opts \\ []), do: Path.join(dir(opts), "ontic.key")

  @doc """
  Whether mcpd was ever set up for Ontic on this machine. mcpd writes the key and Ontic
  never does, so with no key there is no mcpd that could stop.
  """
  @spec set_up?(keyword()) :: boolean()
  def set_up?(opts \\ []), do: File.regular?(key_path(opts))

  @doc "The client token: `{:ok, token}`, or an error naming the file."
  @spec client_token(keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def client_token(opts \\ []) do
    path = token_path(opts)

    case cached(path, &Function.identity/1) do
      nil -> {:error, "No mcpd client token: put it in #{path}."}
      token -> {:ok, token}
    end
  end

  @doc "Ontic's bearer for the mcpd card API."
  def bearer(opts \\ []), do: credential(:bearer, opts)

  @doc "Ontic's BEAM credential for mcpd tool requests."
  def beam_auth(opts \\ []), do: credential(:beam_auth, opts)

  @doc "Signs the claims for a single harness launch."
  def session_token(claims, opts) do
    with {:ok, key} <- credential(:session_key, opts) do
      payload = claims |> Enum.sort() |> Jason.OrderedObject.new() |> Jason.encode!()
      signed = "v1." <> encode(payload)
      {:ok, signed <> "." <> encode(mac(key, signed))}
    end
  end

  @doc "The profile mcpd sees both in the signed claims and in the mount header."
  def profile_header(:antigravity, _profile), do: "antigravity-default"
  def profile_header(:grok, profile), do: "grok-" <> (profile || "personal")

  def profile_header(harness, profile) when harness in [:claude, :codex],
    do: "#{harness}-#{profile || "default"}"

  @doc "The API bearer derived from the trimmed contents of ontic.key."
  @spec derive(String.t()) :: String.t()
  def derive(key), do: encode(mac(key, @label))

  defp credential(name, opts) do
    path = key_path(opts)

    case cached(path, &derive_all/1) do
      nil -> {:error, "No Ontic credential for mcpd: #{path} is missing or empty."}
      credentials -> Map.fetch(credentials, name)
    end
  end

  defp derive_all(key) do
    %{
      bearer: derive(key),
      beam_auth: "v1." <> encode(mac(key, @beam_label)),
      session_key: mac(key, @session_label)
    }
  end

  defp mac(key, value), do: :crypto.mac(:hmac, :sha256, key, value)
  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)

  defp cached(path, derive) do
    if :ets.whereis(@table) == :undefined do
      read(path, derive)
    else
      case stamp(path) do
        nil ->
          :ets.delete(@table, path)
          nil

        stamp ->
          case :ets.lookup(@table, path) do
            [{^path, ^stamp, value}] ->
              value

            _ ->
              value = read(path, derive)
              if stamp(path) == stamp, do: :ets.insert(@table, {path, stamp, value})
              value
          end
      end
    end
  rescue
    ArgumentError -> read(path, derive)
  end

  defp stamp(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> {stat.mtime, stat.size, stat.inode}
      {:error, _} -> nil
    end
  end

  defp read(path, derive) do
    with {:ok, contents} <- File.read(path),
         value when value != "" <- String.trim(contents) do
      derive.(value)
    else
      _ -> nil
    end
  end
end
