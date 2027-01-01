defmodule Ontic.Accounts.Scope do
  @moduledoc """
  Who is calling. Pages read the signed-in owner from `@current_scope.user`;
  OnticWeb.UserAuth assigns it, or nil when no one is signed in. `device_id` is the
  `Ontic.Accounts.Device` they sit at, or nil when that is not known.
  """

  alias Ontic.Accounts.User

  defstruct user: nil, device_id: nil

  @type t :: %__MODULE__{user: User.t(), device_id: Ecto.UUID.t() | nil}

  @doc "The scope for a signed-in user, or nil for none."
  @spec for_user(User.t() | nil, Ecto.UUID.t() | nil) :: t() | nil
  def for_user(user, device_id \\ nil)
  def for_user(%User{} = user, device_id), do: %__MODULE__{user: user, device_id: device_id}
  def for_user(nil, _device_id), do: nil
end
