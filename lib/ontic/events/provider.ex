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
  belongs together, such as a thread or an issue.
  """
  @type event :: %{
          required(:key) => String.t(),
          required(:at) => DateTime.t(),
          required(:kind) => String.t(),
          optional(:resource) => String.t() | nil,
          optional(:subject) => String.t() | nil,
          optional(:actor) => String.t() | nil,
          optional(:text) => String.t() | nil,
          optional(:url) => String.t() | nil
        }

  @type page :: %{events: [event()], cursor: map(), more?: boolean()}

  @doc "The logins of the service on this machine that serve `domain`."
  @callback accounts(domain :: :work | :personal) :: [account()]

  @doc "The filter fields it can answer, of `Ontic.Events.Filter.fields/0`."
  @callback fields() :: [String.t()]

  @doc """
  One page of what happened since `cursor` that a filter of `wanted` may match. The cursor is
  the adapter's own map, `%{}` before the first read. `more?` asks for the next page at once.
  """
  @callback read(account(), wanted :: [Ontic.Events.Filter.t()], cursor :: map()) ::
              {:ok, page()} | {:error, String.t()}
end
