defmodule OnticWeb.ThreadLive.NewChild do
  @moduledoc """
  Send in a new thread (ontic.web.threads.req.send_in_new_thread), for a thread's own page and
  for a linked machine's page (`OnticWeb.Peer.ChildController`): the thread and its first
  message, which `OnticWeb.ThreadLive.Kept` holds until its session takes it.
  """
  require Logger

  alias Ontic.{Attachments, Domains, Instances}
  alias Ontic.Projects.Shared
  alias Ontic.Threads.Child
  alias Ontic.Threads.Thread, as: Record
  alias OnticWeb.ThreadComponents
  alias OnticWeb.ThreadLive.{Kept, Thread}

  @doc """
  Where the new thread of `thread` would work: `:folder` for the same folder, `:worktree` for a
  new one of its own, or nil for a thread that opens none, as a worker's.
  """
  @spec offer(Thread.t() | nil) :: :folder | :worktree | nil
  def offer(%Thread{kind: :chat, agent: %{}, version: %{}, record: record}),
    do: if(Child.own_worktree?(record), do: :worktree, else: :folder)

  def offer(_thread), do: nil

  @doc "What the composer's menu says before they choose, for `offer/1`."
  @spec note(:folder | :worktree | nil) :: String.t() | boolean()
  def note(:worktree), do: "In its own worktree, from main. It does not see changes made here."
  def note(offer), do: offer != nil

  @doc """
  Opens the thread of message `mid` under `thread`, named after `title`, with `text` and the
  attachments `refs` as its first message, or says in words why not.

  `link` is the one domain of a link to which the owner opened all of the thread's project
  (ontic.access.req.shared_project). The new thread then runs on a login of that domain, and the
  link sees it, or it does not open.
  """
  @spec open(Thread.t(), String.t(), String.t(), String.t(), [map()], :work | :personal | nil) ::
          {:ok, Record.t()} | {:error, String.t()}
  def open(thread, mid, title, text, refs, link \\ nil) do
    keep = fn child ->
      with :ok <- seen(child, link), do: keep(child, mid, text, refs)
    end

    with %{} = picks <- thread |> picks() |> on_link(link),
         {:ok, child} <- Child.open(mid, parent(thread, picks), title, keep) do
      {:ok, child}
    else
      {:error, reason} -> {:error, words(reason)}
    end
  end

  @doc "What the toast says once the thread named `title` is there."
  @spec opened(String.t() | nil) :: String.t()
  def opened(nil), do: "Sent in a new thread."
  def opened(title), do: "Sent in “#{Record.display_title(title)}”"

  defp parent(%Thread{agent: agent, project: project, record: record}, picks),
    do: %{agent: agent, project: project, record: record, picks: picks}

  defp picks(%Thread{version: version} = thread),
    do: thread |> ThreadComponents.current_runs() |> Map.put(:permission, version.permission)

  # On another program the thread takes that program's own model.
  defp on_link(picks, nil), do: picks

  defp on_link(%{harness: harness, profile: profile} = picks, link) do
    case Domains.for_link(link, {harness, profile}) do
      {^harness, profile} -> %{picks | profile: profile}
      {other, profile} -> %{harness: other, profile: profile, permission: picks.permission}
      nil -> {:error, "#{Instances.name()} has no #{link} login for a new thread."}
    end
  end

  # Its agent can lead a closed project too, and then the link would not see the thread.
  defp seen(_child, nil), do: :ok

  defp seen(child, link) do
    if link |> Shared.with_link() |> Shared.open?(:thread, child.id),
      do: :ok,
      else: {:error, "A new thread from this one opens only on #{Instances.name()}."}
  end

  # Its attachments go along, since a session takes only those of its own thread.
  defp keep(child, mid, text, refs) do
    scope = child.id |> Thread.load() |> Thread.image_scope(nil)

    shared =
      Enum.reduce_while(refs, [], fn ref, shared ->
        case Attachments.share(ref, scope) do
          {:ok, ref} -> {:cont, [ref | shared]}
          {:error, _reason} -> {:halt, :error}
        end
      end)

    if shared == :error do
      {:error, "An attachment is not there any more. Remove it and attach it again."}
    else
      Kept.keep(child.id, mid, text, Enum.reverse(shared), opens: true)
      :ok
    end
  end

  defp words(words) when is_binary(words), do: words
  defp words({:refused, words}), do: words

  defp words(reason) do
    Logger.warning("a thread did not open from another one: #{Thread.reason_word(reason)}")
    "The new thread did not open. Your message is still here. Send it again."
  end
end
