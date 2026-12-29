defmodule Ontic.Events.Provider do
  @moduledoc """
  A service whose events agents can subscribe to (ontic.events). Its adapter reads and says
  what it saw. `Ontic.Events` keeps, matches and forgets.

  An adapter never changes anything at the service, and a read never waits for a person.
  """

  @typedoc "A login of the service on this machine, as the service names both."
  @type account :: %{workspace: String.t(), login: String.t()}

  @typedoc """
  One thing that happened. `key` names the object, the action and the change, so the same
  event read twice has the same key and two changes of one object have two. `subject` is what
  belongs together, such as a thread or an issue. `outside?` is false only when the adapter knows
  that the author belongs to the workspace's own organization. Left out, it counts as true.
  """
  @type event :: %{
          required(:key) => String.t(),
          required(:at) => DateTime.t(),
          required(:kind) => String.t(),
          optional(:resource) => String.t() | nil,
          optional(:subject) => String.t() | nil,
          optional(:actor) => String.t() | nil,
          optional(:outside?) => boolean(),
          optional(:text) => String.t() | nil,
          optional(:url) => String.t() | nil
        }

  @type page :: %{events: [event()], cursor: map(), more?: boolean()}

  @doc "The logins of the service on this machine that serve `domain`."
  @callback accounts(domain :: :work | :personal) :: [account()]

  @doc "The filter fields it can answer, of `Ontic.Events.Filter.fields/0`."
  @callback fields() :: [String.t()]

  @doc """
  What a person reads for an event's `kind`, such as "new message" for "message.created". Without
  it, or for a kind it answers nil, the kind stands as it is.
  """
  @callback kind_words(kind :: String.t()) :: String.t() | nil
  @optional_callbacks kind_words: 1

  @doc """
  One page of what happened since `cursor` that a filter of `wanted` may match. The cursor is
  the adapter's own map, `%{}` before the first read and after everybody left. `more?` asks for
  the next page at once. `:wait` is for a service that wants no request for so many seconds:
  nothing asks it until then.
  """
  @callback read(account(), wanted :: [Ontic.Events.Filter.t()], cursor :: map()) ::
              {:ok, page()}
              | {:error, String.t()}
              | {:wait, seconds :: pos_integer(), String.t()}
end
