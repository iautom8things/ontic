defmodule Ontic.Mcpd.Client do
  @moduledoc """
  Ontic's calls to mcpd, as client ontic (`X-Mcpd-Client: ontic`).

    * Reads (B2): `call/3` runs a tool on Ontic's read list only. A call for
      any other tool answers an error and sends nothing. A Jira read names
      the profile `ontic-work` (`X-Mcpd-Profile`): mcpd fences its
      jira mount to the profiles its config lists and refuses a caller that
      names none. The slack mount is not fenced, so a Slack read names none.
    * Cards (D1): `submit/5` is the `tools/call` of a gated write or
      `relay.ask` with its `_meta.ontic` block, which blocks until the owner
      decides the card or mcpd refuses it; only `Ontic.Holds.Sender` calls
      it. `list_cards/1` (`GET /ontic/cards`), `decide/2` (`POST
      /ontic/cards/decide`) and `outcome/2` (`GET /ontic/holds/<ref>`) go to
      mcpd's loopback API with the bearer from `Ontic.Mcpd.Keys`.

  The client token and the bearer leave Ontic only in mcpd's request
  headers: no log line, error, result or row holds them.

  The implementation comes from `config :ontic, Ontic.Mcpd.Client, impl:
  module` and defaults to `Ontic.Mcpd.HTTP`. Options pass to it
  (`Ontic.Mcpd.HTTP` takes `:base_url`, `:token` and `:dir`).
  """

  @typedoc "Why a submit made no card, or lost it: before any card, or mid-call."
  @type submit_error :: {:unreachable | :refused | :broken, String.t()}

  @typedoc "A refusal from mcpd's loopback API, or a failure to reach it."
  @type api_error :: {:refused, String.t(), String.t()} | {:failing, String.t()}

  @typedoc "A card read can distinguish a transport failure for the poller's backoff."
  @type card_error :: api_error() | {:unreachable, String.t()}

  @doc "Calls `tool` on mcpd's `mount` with `arguments`."
  @callback call_tool(mount :: String.t(), tool :: String.t(), arguments :: map(), keyword()) ::
              {:ok, map()} | {:error, String.t()}

  @doc """
  The `tools/call` of a gated tool with `_meta.ontic` set to `meta`. It
  returns mcpd's result once the card is decided, expired or refused.
  """
  @callback submit(String.t(), String.t(), map(), map(), keyword()) ::
              {:ok, map()} | {:error, submit_error()}

  @doc "Every pending card, as `GET /ontic/cards` renders them."
  @callback list_cards(keyword()) :: {:ok, map()} | {:error, card_error()}

  @doc "Decides one card: `POST /ontic/cards/decide` with `body`."
  @callback decide(body :: map(), keyword()) :: {:ok, map()} | {:error, api_error()}

  @doc "mcpd's recorded outcome for a hold ref: `GET /ontic/holds/<ref>`."
  @callback outcome(String.t(), keyword()) :: {:ok, map()} | {:error, api_error()}

  @doc "Closes the resources for one signed session launch."
  @callback close_session(String.t(), map(), keyword()) :: {:ok, map()} | {:error, api_error()}

  @doc "Reconciles session resources against Ontic's active launches."
  @callback reconcile_sessions(map(), keyword()) :: {:ok, map()} | {:error, api_error()}

  @doc "The state of every mount with event reads: `GET /ontic/events/probe`. It never prompts."
  @callback events_probe(keyword()) :: {:ok, map()} | {:error, api_error()}

  @doc "One page of a listed event read: `POST /ontic/events/read` with `body`."
  @callback events_read(body :: map(), keyword()) ::
              {:ok, map()} | {:error, api_error() | {:wait, pos_integer(), String.t()}}

  # Read tools, each with the mount that serves it.
  @reads %{
    "slack_unreads" => "slack",
    "slack_search_messages" => "slack",
    "slack_conversations_history" => "slack",
    "slack_conversations_replies" => "slack",
    "slack_message_get" => "slack",
    "slack_channels_list" => "slack",
    "slack_users_search" => "slack",
    "slack_usergroups_list" => "slack",
    "jira_get_issue" => "jira",
    "jira_search" => "jira",
    "artifact_read" => "exoterm-artifacts"
  }

  @doc """
  The one profile Ontic names to mcpd: on every Jira read, and on a work-domain
  hold's submit (`Ontic.Holds.Sender`). mcpd's jira mount lists it.
  """
  @spec work_profile() :: String.t()
  def work_profile, do: Ontic.Compat.HostDefaults.mcp_profile()

  @doc "The tools Ontic may call through mcpd."
  @spec read_list() :: [String.t()]
  def read_list, do: @reads |> Map.keys() |> Enum.sort()

  @doc """
  Calls a read tool and returns mcpd's `tools/call` result. A Jira read
  names `work_profile/0`. Options pass to the implementation.
  """
  @spec call(String.t(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def call(tool, arguments \\ %{}, opts \\ []) do
    case Map.fetch(@reads, tool) do
      {:ok, mount} ->
        impl().call_tool(mount, tool, arguments, read_profile(mount) ++ opts)

      :error ->
        {:error, "#{tool} is not on Ontic's mcpd read list, so no request was sent."}
    end
  end

  defp read_profile("jira"), do: [profile: work_profile()]
  defp read_profile(_unfenced), do: []

  @doc "Submits a card: see the `c:submit/5` callback."
  @spec submit(String.t(), String.t(), map(), map(), keyword()) ::
          {:ok, map()} | {:error, submit_error()}
  def submit(mount, tool, arguments, meta, opts \\ []),
    do: impl().submit(mount, tool, arguments, meta, opts)

  @doc "Lists mcpd's pending cards: `%{\"cards\" => [...], \"draining\" => boolean}`."
  @spec list_cards(keyword()) :: {:ok, map()} | {:error, card_error()}
  def list_cards(opts \\ []), do: impl().list_cards(opts)

  @doc "Decides a card by hold ref or card id."
  @spec decide(map(), keyword()) :: {:ok, map()} | {:error, api_error()}
  def decide(body, opts \\ []), do: impl().decide(body, opts)

  @doc "mcpd's recorded outcome for a hold ref."
  @spec outcome(String.t(), keyword()) :: {:ok, map()} | {:error, api_error()}
  def outcome(hold_ref, opts \\ []), do: impl().outcome(hold_ref, opts)

  @doc "Closes the resources for one signed session launch."
  @spec close_session(String.t(), map(), keyword()) :: {:ok, map()} | {:error, api_error()}
  def close_session(sid, body, opts \\ []), do: impl().close_session(sid, body, opts)

  @doc "Reconciles session resources against Ontic's active launches."
  @spec reconcile_sessions(map(), keyword()) :: {:ok, map()} | {:error, api_error()}
  def reconcile_sessions(body, opts \\ []), do: impl().reconcile_sessions(body, opts)

  @doc "The state of every mount with event reads, or of `mount` alone."
  @spec events_probe(keyword()) :: {:ok, map()} | {:error, api_error()}
  def events_probe(opts \\ []), do: impl().events_probe(opts)

  @doc "One page of an event read. `:wait` when the service wants a pause of so many seconds."
  @spec events_read(map(), keyword()) ::
          {:ok, map()} | {:error, api_error() | {:wait, pos_integer(), String.t()}}
  def events_read(body, opts \\ []), do: impl().events_read(body, opts)

  defp impl do
    if Ontic.Runtime.Profiles.native?(),
      do: Ontic.Mcpd.Disabled,
      else: Keyword.get(Ontic.Env.get(__MODULE__, []), :impl, Ontic.Mcpd.HTTP)
  end
end
