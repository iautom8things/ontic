defmodule Ontic.Events.Provider do
  @moduledoc """
  A service whose events agents can subscribe to (ontic.events). Its adapter reads and says
  what it saw. `Ontic.Events` keeps, matches and forgets.

  An adapter never changes anything at the service, and a read never waits for a person.
  """

  @typedoc """
  A login of the service on this machine. With `error`, a sentence for a person, nothing can be
  read with it now, as while it needs a sign-in. Its workspace can be unknown then. A `note` is a
  sentence about one that can be read, but not in full. With `principal` an answer read for anybody
  else is an error.
  """
  @type account :: %{
          required(:workspace) => String.t() | nil,
          required(:login) => String.t(),
          optional(:error) => String.t(),
          optional(:note) => String.t(),
          optional(:principal) => String.t()
        }

  @typedoc "Why there is no login: the machine never had the service, or something does not work."
  @type missing :: {:absent | :failing, String.t()}

  @typedoc """
  One thing that happened. `key` names the object, the action and the change, so the same
  event read twice has the same key and two changes of one object have two. `subject` is what
  belongs together, such as a thread or an issue. `outside?` is false only when the adapter knows
  that the author belongs to the workspace's own organization. Left out, it counts as true.
  `direct?` says that it came as a direct message, for who follows all of them. `echo?` says that
  the login itself wrote it for an agent, so it wakes nobody and is only counted. With
  `asked_only?` it is only for a filter that names its kind. `places` names every place it is in,
  where that can be more than `resource`. `withheld?` says that the adapter keeps a text back that
  fewer people may read, so a filter that looks for words cannot rule the event out.
  """
  @type event :: %{
          required(:key) => String.t(),
          required(:at) => DateTime.t(),
          required(:kind) => String.t(),
          optional(:resource) => String.t() | nil,
          optional(:subject) => String.t() | nil,
          optional(:actor) => String.t() | nil,
          optional(:outside?) => boolean(),
          optional(:direct?) => boolean(),
          optional(:echo?) => boolean(),
          optional(:asked_only?) => boolean(),
          optional(:withheld?) => boolean(),
          optional(:places) => [String.t()],
          optional(:text) => String.t() | nil,
          optional(:url) => String.t() | nil
        }

  @typedoc """
  How something stands now (ontic.events.states). Only the newest one of a `subject` matters, so
  it takes the place of one that still waits. `resource` is what a wish names. `facts` has text
  keys and holds listed fields alone, never words of a stranger.
  """
  @type state :: %{
          kind: String.t(),
          resource: String.t(),
          subject: String.t(),
          facts: map()
        }

  @typedoc """
  `trouble` is a sentence about a part that cannot be read while the rest can, such as a channel
  that is gone. It stands as the source's error until a page comes without it.
  """
  @type page :: %{
          required(:events) => [event()],
          required(:cursor) => map(),
          required(:more?) => boolean(),
          optional(:states) => [state()],
          optional(:trouble) => String.t() | nil
        }

  @doc """
  The logins of the service on this machine that serve `domain`, also those with an error. It
  may ask over the network, so no page waits for it while it draws.
  """
  @callback accounts(domain :: :work | :personal) :: [account()]

  @doc "The filter fields it can answer, of `Ontic.Events.Filter.fields/0`."
  @callback fields() :: [String.t()]

  @doc """
  What a person reads for an event's `kind`, such as "new message" for "message.created". Without
  it, or for a kind it answers nil, the kind stands as it is.
  """
  @callback kind_words(kind :: String.t()) :: String.t() | nil

  @doc "Every kind of event it can bring, to choose from."
  @callback kinds() :: [String.t()]

  @doc "The kinds among `kinds/0` that only a filter that names them hears, each with a word for many."
  @callback asked_kinds() :: %{String.t() => String.t()}

  @doc """
  The resources of `account` to choose from, such as channels or projects. The list can be
  incomplete, so whoever shows it takes a typed name too. It may ask over the network.
  """
  @callback resources(account()) :: {:ok, [String.t()]} | {:error, String.t()}

  @doc """
  Whether the service is on this machine at all, signed in or not. It answers from memory, since
  each session's list of tools asks. Without it the service counts as here.
  """
  @callback here?() :: boolean()

  @doc """
  Why `accounts/1` names no login at all, and the step that helps, in a sentence or two for a
  person. nil when it cannot say. It may ask another program.
  """
  @callback missing() :: missing() | nil

  @doc """
  The filter as it is kept, for an adapter that cannot take every one, or why it refuses it. `by`
  is a session's id or the owner. It may ask over the network. The facts are for who asked, such
  as the short id of an issue it named by number.
  """
  @callback check(account(), Ontic.Events.Filter.t(), by :: String.t() | :owner) ::
              {:ok, Ontic.Events.Filter.t()}
              | {:ok, Ontic.Events.Filter.t(), facts :: map()}
              | {:error, String.t()}

  @doc "The kinds that are states and no events. No agent can subscribe to them."
  @callback state_kinds() :: [String.t()]

  @doc "Whose login `account` is, as each of its pages names it, or why mcpd does not say."
  @callback principal(account()) :: {:ok, String.t()} | {:error, String.t()}

  @doc """
  `cursor` as another login of the same person can go on from it: without marks for the next page
  and names that were looked up, and with all that says what was told. The next read begins anew
  from there (`Ontic.Events.Home`).
  """
  @callback restart(cursor :: map()) :: map()

  @doc """
  What a person reads below the places when they subscribe an agent, for an adapter where a wish
  without a place does not mean every place.
  """
  @callback places_help() :: String.t()

  @doc "What a person reads below a list of places that is not whole: what it leaves out."
  @callback left_out() :: String.t()

  @doc """
  The filter with people and threads written as the service writes them, for an adapter that takes
  them in more than one way, or why it refuses them. It asks nobody, since the login can be on
  another machine (`Ontic.Events.Linked`).
  """
  @callback tidy(Ontic.Events.Filter.t()) :: {:ok, Ontic.Events.Filter.t()} | {:error, String.t()}

  @doc """
  Whether `filter` asks for direct messages, one conversation or all. Only an adapter whose service
  has them defines it, and its owner then has a switch for all of them.
  """
  @callback direct?(Ontic.Events.Filter.t()) :: boolean()

  @doc "The cursor without what it knows of the direct messages that no subscription names."
  @callback forget_direct(map()) :: map()

  @optional_callbacks kind_words: 1,
                      direct?: 1,
                      forget_direct: 1,
                      kinds: 0,
                      asked_kinds: 0,
                      resources: 1,
                      here?: 0,
                      missing: 0,
                      check: 3,
                      state_kinds: 0,
                      principal: 1,
                      restart: 1,
                      places_help: 0,
                      left_out: 0,
                      tidy: 1

  @doc """
  One page of what happened since `cursor` that a filter of `wanted` may match. The cursor is
  the adapter's own map, `%{}` before the first read and after everybody left. `more?` asks for
  the next page at once. `:wait` is for a service that wants no request for so many seconds:
  nothing asks it until then. A filter for states also has `readers`, the ids of the wishes it
  stands for, so that a new one gets a state at once.
  """
  @callback read(account(), wanted :: [Ontic.Events.Filter.t()], cursor :: map()) ::
              {:ok, page()}
              | {:error, String.t()}
              | {:sign_in, String.t()}
              | {:wait, seconds :: pos_integer(), String.t()}
end
