defmodule Ontic.CertificatesTest do
  # async: false -- it replaces OTP's certificate store, which the whole VM shares.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  @moduletag :ops
  @moduletag spec: "ontic.platform.readable_certificates"

  setup do
    on_exit(fn -> :public_key.cacerts_clear() end)
  end

  test "a certificate with a bad name is left out of the store and the others stay" do
    good = root("good")
    # The country has to be printable text. OTP's own check lets UTF-8 text pass.
    bad = root("bad") |> :binary.replace(<<6, 3, 85, 4, 6, 19, 2>>, <<6, 3, 85, 4, 6, 12, 2>>)
    trust([good, bad])

    assert_raise MatchError, fn -> :public_key.pkix_decode_cert(bad, :plain) end

    log = capture_log(fn -> assert Ontic.Certificates.use_readable() == {:ok, 1} end)
    assert log =~ "cannot be read: 1"
    assert [{:cert, ^good, _}] = :public_key.cacerts_get()
    assert Ontic.Certificates.use_readable() == {:ok, 0}
  end

  defp root(name) do
    %{cert: der} = :public_key.pkix_test_root_cert(String.to_charlist(name), [])
    der
  end

  defp trust(certificates) do
    file = Path.join(Ontic.TestTmp.dir!("certificates"), "store.pem")
    entries = for der <- certificates, do: {:Certificate, der, :not_encrypted}
    File.write!(file, :public_key.pem_encode(entries))
    :ok = :public_key.cacerts_load(file)
    assert length(:public_key.cacerts_get()) == length(certificates)
  end
end
