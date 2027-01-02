defmodule Ontic.Certificates do
  @moduledoc """
  The system's certificates that every HTTPS request of this VM trusts
  (ontic.platform.readable_certificates).

  OTP loads a certificate whose name breaks the format's rules. An HTTP client may
  read each certificate once more, more strictly. Mint before 1.12.1 raised on that
  one, so a single such certificate in a keychain broke every HTTPS request.
  `use_readable/0` leaves it out of OTP's own store, which is where each client
  looks. No request needs options for it.
  """
  require Logger

  @doc "Keeps only the certificates that can be read. A machine without a bad one keeps its store."
  @spec use_readable() :: {:ok, left_out :: non_neg_integer()} | {:error, term()}
  def use_readable do
    {readable, unreadable} = Enum.split_with(:public_key.cacerts_get(), &readable?/1)

    with [_ | _] <- unreadable, :ok <- load(readable) do
      Logger.warning("Left out system certificates that cannot be read: #{length(unreadable)}")
      {:ok, length(unreadable)}
    else
      [] -> {:ok, 0}
      {:error, reason} -> failed(reason)
    end
  rescue
    error -> failed(error)
  end

  defp failed(reason) do
    Logger.error("Could not check the system's certificates: " <> inspect(reason, limit: 20))
    {:error, reason}
  end

  # OTP takes a new store only from a file.
  defp load(certificates) do
    dir = Ontic.Paths.cache_dir()

    file =
      Path.join(dir, "certificates-#{System.unique_integer([:positive])}-#{System.pid()}.pem")

    entries = for {:cert, der, _otp} <- certificates, do: {:Certificate, der, :not_encrypted}

    try do
      with :ok <- File.mkdir_p(dir),
           :ok <- File.write(file, :public_key.pem_encode(entries), [:exclusive]),
           do: :public_key.cacerts_load(file)
    after
      File.rm(file)
    end
  end

  defp readable?({:cert, der, _otp}) do
    :public_key.pkix_decode_cert(der, :plain)
    true
  rescue
    _unreadable -> false
  end
end
