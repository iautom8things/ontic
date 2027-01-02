defmodule Ontic.Runtime.Inbox.Row do
  @moduledoc """
  One message waiting for a session's next turn boundary: the owner's, an
  agent's, or a system message such as a hold decision or Recovery's
  continue line. Its text is cleared once the session sends it to the
  harness. An agent's message from another machine names that machine and
  the agent in `sender_instance` and `sender_name`.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  @doc "Wake sources that recheck project rules at enqueue and again on turn claim."
  defguard scheduled_wake?(via)
           when via in [
                  "schedules",
                  "command.routine",
                  "watches",
                  "pr.watch",
                  "pm.handoff",
                  "events"
                ]

  schema "session_inbox" do
    field :session_id, Ecto.UUID
    field :sender_session_id, Ecto.UUID
    field :sender_instance, :string
    field :sender_name, :string
    field :via, :string
    field :message_id, :string
    field :by, Ontic.Compat.LegacyOwner, values: [:owner, :agent, :system, :peer]
    field :text, :string
    field :attachments, :map, default: %{}
    field :delivered_at, :utc_datetime_usec
    timestamps()
  end

  @doc "Only a PM prompt stamped at enqueue has a reader block to remove. Nil once delivered."
  @spec owner_text(map()) :: String.t() | nil
  def owner_text(%{via: "pm.workspace", text: text}) when is_binary(text) do
    case String.split(text, "</ontic-context>\n\n", parts: 2) do
      [_, body] -> body
      _ -> text
    end
  end

  def owner_text(%{text: text}), do: text

  @doc """
  The attachment references kept after delivery: the pictures, then the other
  files. A row from before "files" holds its PDFs and text under "images".
  """
  def images(%{} = attachments) do
    for key <- ["images", "files"],
        ref <- attachments[key] || [],
        do: Ontic.Attachments.normalize(ref)
  end

  @doc "A waiting row as the session core takes it."
  @spec message(t()) :: Ontic.Runtime.Session.Core.message()
  def message(%__MODULE__{} = row) do
    %{
      id: row.id,
      message_id: row.message_id,
      by: row.by,
      text: row.text || "",
      attachments: images(row.attachments),
      sender_session_id: row.sender_session_id,
      sender_instance: row.sender_instance,
      sender_name: row.sender_name,
      watch_domain: watch_domain(row),
      pr_events: row.attachments["pr_events"],
      via: row.via
    }
  end

  defp watch_domain(%{attachments: %{"watch_domain" => "work"}}), do: :work
  defp watch_domain(%{attachments: %{"watch_domain" => "personal"}}), do: :personal

  # N-1 queued these with a stable watch ID but no domain. Unknown origins
  # require Personal access, so deleting a watch cannot widen access.
  defp watch_domain(%{by: :peer, via: "watches", message_id: "watch-" <> rest}),
    do: legacy_domain(Ontic.Watches.Watch, rest)

  defp watch_domain(%{by: :peer, via: "pr.watch", message_id: "pr-watch-" <> rest}),
    do: legacy_domain(Ontic.PrWatcher.Watch, rest)

  defp watch_domain(%{by: :peer, via: via}) when via in ["watches", "pr.watch"], do: :personal
  defp watch_domain(_), do: nil

  defp legacy_domain(schema, <<id::binary-size(36), "-", _::binary>>) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %{domain: :work} <- Ontic.Repo.get(schema, uuid) do
      :work
    else
      _ -> :personal
    end
  end

  defp legacy_domain(_, _), do: :personal
end
