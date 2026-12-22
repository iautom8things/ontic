defmodule Ontic.Accounts.Scope do
  @moduledoc """
  Who is calling. Pages read the signed-in owner from `@current_scope.user`;
  OnticWeb.UserAuth assigns it, or nil when no one is signed in.
  """

  alias Ontic.Accounts.User

  defstruct user: nil

  @type t :: %__MODULE__{user: User.t()}

  @doc "The scope for a signed-in user, or nil for none."
  @spec for_user(User.t() | nil) :: t() | nil
  def for_user(%User{} = user), do: %__MODULE__{user: user}
  def for_user(nil), do: nil
end
