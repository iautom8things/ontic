defmodule Ontic.Accounts.Device do
  @moduledoc """
  A browser, phone or app that is signed in (ontic.decision.trusted_devices). It holds every
  session token this browser had, since one in use swaps its token each week.
  """
  use Ontic, :schema

  alias Ontic.Accounts.{User, UserToken}

  @type t :: %__MODULE__{}

  schema "devices" do
    # What the browser said of itself, and what the owner calls it.
    field :name, :string
    field :own_name, :string
    belongs_to :user, User
    has_many :tokens, UserToken

    timestamps(updated_at: false)
  end

  @browsers [
    {~r/Edg(A|iOS)?\//, "Edge"},
    {~r/OPR\/|OPiOS\//, "Opera"},
    {~r/Firefox\/|FxiOS\//, "Firefox"},
    {~r/Chrome\/|CriOS\/|Chromium\//, "Chrome"},
    {~r/Safari\//, "Safari"}
  ]
  # A web view without a browser's name: Ontic.app, or Ontic on the home screen of a phone.
  @app {~r/AppleWebKit\//, "Ontic app"}
  @systems [
    {~r/iPhone/, "iPhone"},
    {~r/iPad/, "iPad"},
    {~r/Android/, "Android"},
    {~r/Macintosh/, "Mac"},
    {~r/Windows/, "Windows"},
    {~r/CrOS/, "ChromeOS"},
    {~r/Linux/, "Linux"}
  ]

  @doc ~S"""
  The name of the browser that sent the user agent `agent`, such as "Safari on iPhone".
  """
  @spec name(String.t() | nil) :: String.t()
  def name(agent) when is_binary(agent) do
    browser = find(@browsers ++ [@app], agent) || "Browser"
    if system = find(@systems, agent), do: "#{browser} on #{system}", else: browser
  end

  def name(_none), do: "Browser"

  defp find(names, agent),
    do: Enum.find_value(names, fn {says, name} -> if agent =~ says, do: name end)
end
