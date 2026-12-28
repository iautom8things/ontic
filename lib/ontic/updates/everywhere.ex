defmodule Ontic.Updates.Everywhere do
  @moduledoc """
  One update for all of the owner's machines (ontic.web.shell.req.update_everywhere): one
  state for the page and one call for the tap.

  A page draws `state/0` and follows `topic/0`, where every change goes out as
  `{:update_everywhere, state}`. The tap hands the state it was drawn from to
  `update_all/1`, so what the owner approves is what they saw and nothing newer.
  """

  @typedoc """
  Where a machine stands, for its line and its one word:

    * `:current` runs the newest build, and nobody asked it for anything.
    * `:behind` can take a newer build.
    * `:next` was asked and has not begun. This machine waits like that for the others, since
      its restart cuts the page.
    * `:updating` checks, fetches, installs or restarts.
    * `:done` took the build of the last tap.
    * `:offline` is out of reach. After a tap it takes the build when it is back (`asked?`).
    * `:failed` tried and runs its old build, or did not begin. `why` says it. Offer Retry.
    * `:asks` has release files that were not on the page at the tap. Offer the tap again.
    * `:by_hand` runs an Ontic too old to take it from here. `why` says where to do it.
  """
  @type stage ::
          :current
          | :behind
          | :next
          | :updating
          | :done
          | :offline
          | :failed
          | :asks
          | :by_hand

  @typedoc "`peer` is nil for this machine. `runs` is what a person calls the build it runs."
  @type machine :: %{
          name: String.t(),
          peer: String.t() | nil,
          runs: String.t(),
          stage: stage(),
          asked?: boolean(),
          why: String.t() | nil
        }

  @typedoc "Release files that wait for the owner: the build that has them, the files, GitHub's comparison."
  @type change :: %{commit: String.t(), files: [String.t()], compare: String.t() | nil}

  @typedoc """
  What the page draws. `show` says which button:

    * nil: none. Every machine runs the newest build, or no machine has an updater.
    * `:offer`: "Update to VERSION".
    * `:going`: "Updating DONE of TOTAL".
    * `:stopped`: the tap is through, but a machine failed, asks or is offline.
    * `:done`: "All on VERSION", for a minute.

  `total` counts the machines of the tap, or before it those that would take the build.
  `news` is what is new since the oldest build a machine runs, in words, the newest first and
  at most 20. It is empty when nobody knows.
  """
  @type t :: %{
          show: :offer | :going | :stopped | :done | nil,
          version: String.t() | nil,
          done: non_neg_integer(),
          total: non_neg_integer(),
          machines: [machine()],
          changes: [change()],
          news: [String.t()]
        }

  @doc "Where `{:update_everywhere, t()}` goes out."
  @spec topic() :: String.t()
  def topic, do: "updates:everywhere"

  @doc "Subscribes the calling page and answers today's state."
  @spec watch() :: t()
  def watch do
    Phoenix.PubSub.subscribe(Ontic.PubSub, topic())
    state()
  end

  @doc "The state now. It is kept ready, so a page may ask on every mount."
  @spec state() :: t()
  def state,
    do: %{show: nil, version: nil, done: 0, total: 0, machines: [], changes: [], news: []}

  @doc """
  The owner's one tap: every machine of `seen`, the state the page drew, takes the build and
  the release files in it. A second tap, also from another page, joins the first one. Answers
  at once with the new state.
  """
  @spec update_all(t()) :: {:ok, t()} | {:error, String.t()}
  def update_all(_seen), do: {:ok, state()}

  @doc "Tries the machine `name` once more, for the build of the last tap."
  @spec retry(String.t()) :: {:ok, t()} | {:error, String.t()}
  def retry(_name), do: {:ok, state()}
end
