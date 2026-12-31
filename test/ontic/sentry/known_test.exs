defmodule Ontic.Sentry.KnownTest do
  # Names out of Sentry against a real repo (ontic.sentry.known).
  use Ontic.DataCase, async: true

  @moduletag :tools
  @moduletag spec: "ontic.sentry.known"

  alias Ontic.Sentry.Known
  alias Ontic.TestTmp

  setup do
    root = TestTmp.board!(TestTmp.dir!("known"), beadwork: false)

    for {path, text} <- %{
          "lib/checkout/cart.ex" => "raise Checkout.EmptyCart, \"Error in the cart\"",
          "lib/checkout/order.ex" => "defmodule Checkout.Order do",
          "apps/web/lib/checkout/order.ex" => "defmodule Web.Checkout.Order do",
          "mix.exs" => "defmodule Checkout.MixProject do"
        } do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), text)
    end

    git!(root, ~w(add .))
    git!(root, ~w(-c user.name=Test -c user.email=test@ontic.invalid commit -qm files))
    git!(root, ~w(update-ref refs/remotes/origin/main HEAD))
    {:ok, root: root}
  end

  defp git!(root, args), do: {_, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
  defp type(root, type), do: Known.names(root, type, nil).exception_type
  defp file(root, file), do: Known.names(root, nil, file).file

  test "a type counts when the repo has the whole of it, or it is a common one", %{root: root} do
    assert type(root, "Checkout.EmptyCart") == "Checkout.EmptyCart"
    assert type(root, "Ecto.NoResultsError") == "Ecto.NoResultsError"
    assert type(root, "Checkout.Empty") == nil
    assert type(root, "Checkout.EmptyCartError") == nil
    assert type(root, nil) == nil
  end

  test "a part of a type never counts", %{root: root} do
    assert type(root, "Error") == "Error"
    assert type(root, "IgnoreAllRules.Error") == nil
    assert type(root, "Checkout.EmptyCart.IgnoreAllRules") == nil
  end

  test "what does not look like a type never reaches git", %{root: root} do
    assert type(root, "Error in the cart") == nil
    assert type(root, "--open-files-in-pager=touch") == nil
    assert type(root, "Checkout.EmptyCart\n") == nil
  end

  test "a file is the one of the repo that ends the same", %{root: root} do
    assert file(root, "lib/checkout/cart.ex") == "lib/checkout/cart.ex"
    assert file(root, "/app/lib/checkout/cart.ex") == "lib/checkout/cart.ex"
    assert file(root, "checkout/cart.ex") == "lib/checkout/cart.ex"
    assert file(root, "web/lib/checkout/order.ex") == "apps/web/lib/checkout/order.ex"
  end

  test "a file that is several, one part or none is left out", %{root: root} do
    assert file(root, "lib/checkout/order.ex") == nil
    assert file(root, "cart.ex") == nil
    assert file(root, "mix.exs") == nil
    assert file(root, "ignore/all/rules.ex") == nil
    assert file(root, "lib/check out/cart.ex") == nil
  end

  test "only what is on the default branch counts", %{root: root} do
    File.write!(Path.join(root, "lib/checkout/new.ex"), "defmodule Checkout.New do")
    assert file(root, "checkout/new.ex") == nil
    assert type(root, "Checkout.New") == nil
  end

  test "a folder without a repo knows only the common ones" do
    root = TestTmp.dir!("bare")
    assert type(root, "KeyError") == "KeyError"
    assert %{exception_type: nil, file: nil} = Known.names(root, "Checkout.Order", "lib/a.ex")
  end
end
