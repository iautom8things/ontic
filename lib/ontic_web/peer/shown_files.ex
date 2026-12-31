defmodule OnticWeb.Peer.ShownFiles do
  @moduledoc """
  The pictures that an agent showed the owner in a thread, for a link that sees the thread's
  project only in part (ontic.access.req.shared_project). A picture that an agent only read has
  an id of the same form, so the page of the thread tells the two apart.

  The page and the stream note what they send (`note/2`), so the picture that is asked for right
  after costs no second look. After a restart the thread is read back until it is found.
  """

  alias OnticWeb.ThreadLive.{Remote, Thread}

  @table :ontic_shown_files
  @most 20_000
  @page 200
  # How far back a thread is read for a picture that no page named since the start.
  @pages 40

  @doc "Notes the pictures that `entries`, as they go to a link for `only`, show."
  @spec note([map()], atom()) :: :ok
  def note(entries, only) do
    case for id <- ids(entries), do: {{only, id}} do
      [] ->
        :ok

      rows ->
        if :ets.info(@table, :size) > @most, do: :ets.delete_all_objects(@table)
        :ets.insert(@table, rows)
        :ok
    end
  end

  @doc "Notes the copy `id` that the file of a card became when a link for `only` opened it."
  @spec note_copy(String.t(), atom()) :: :ok
  def note_copy(id, only), do: note([%{"type" => "shown", "shown" => [id]}], only)

  @doc "Whether `id` was noted for a link for `only`."
  @spec noted?(String.t(), atom()) :: boolean()
  def noted?(id, only), do: :ets.member(@table, {only, id})

  @doc "Whether an agent showed the picture `id` in `thread`, in what a link for `only` reads of it."
  @spec shown?(Thread.t(), String.t(), atom()) :: boolean()
  def shown?(thread, id, only),
    do: noted?(id, only) or found?(thread, id, only, nil, @pages)

  defp found?(_thread, _id, _only, _before, 0), do: false

  defp found?(thread, id, only, before, left) do
    {page, _state, _session} =
      Remote.page(thread, limit: @page, before: before, only: only, opened: true)

    note(page["entries"], only)

    cond do
      id in ids(page["entries"]) -> true
      page["cursor"] == nil -> false
      true -> found?(thread, id, only, page["cursor"], left - 1)
    end
  end

  defp ids(entries), do: for(%{"type" => "shown", "shown" => ids} <- entries, id <- ids, do: id)
end
