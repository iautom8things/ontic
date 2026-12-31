defmodule OnticWeb.ProjectLive.LinkedUploads do
  @moduledoc """
  Upload files for a project on a linked machine (ontic.web.project.req.linked_upload).

  The browser gives a file to this machine, which sends it on, one file at a time. The file stays
  the upload's own temporary one, so it goes when the page closes or the owner removes it. Nothing
  of it is kept here.
  """
  import Phoenix.Component, only: [assign: 2, update: 3]
  import Phoenix.LiveView

  alias Ontic.Fleet.{Reach, Remote, Store}
  alias OnticWeb.LinkedAsk

  def allow(socket) do
    allow_upload(
      socket,
      :transcript,
      [accept: :any, max_entries: 1_000, auto_upload: true, progress: &progress/3] ++
        OnticWeb.UploadWriter.opts()
    )
  end

  # The uploads that are whole here wait in the order they arrived.
  defp progress(:transcript, %{done?: true} = entry, socket),
    do: {:noreply, socket |> update(:unsent, &(&1 ++ [entry])) |> send_next()}

  defp progress(:transcript, _entry, socket), do: {:noreply, socket}

  @doc "Whether the machine `name` takes files, or why not."
  @spec refusal(String.t()) :: String.t() | nil
  def refusal(name) do
    case Store.get(name) do
      %{status: :online, snapshot: %{"capabilities" => %{"project_uploads" => true}}} ->
        nil

      %{status: :online} ->
        Reach.no_acts(
          name,
          "#{name} runs an older Ontic, so it takes no files from here. Update it there."
        )

      _away ->
        LinkedAsk.undone(name, :offline)
    end
  end

  defp send_next(%{assigns: %{sending: nil, unsent: [entry | rest]}} = socket) do
    %{instance: instance, slug: slug} = socket.assigns
    %{path: path} = consume_uploaded_entry(socket, entry, &{:postpone, &1})
    file = %{path: path, name: entry.client_name}

    socket
    |> assign(sending: entry, unsent: rest)
    |> start_async(:linked_upload, fn ->
      case refusal(instance) do
        nil -> Remote.put_upload(instance, slug, file)
        why -> {:error, {:refused, why}}
      end
    end)
  end

  defp send_next(socket), do: socket

  @doc "Removes the file `ref`. One that is on its way is not whole there, so that machine drops it."
  def cancel(%{assigns: %{sending: %{ref: ref}}} = socket, ref) do
    socket
    |> cancel_async(:linked_upload)
    |> assign(sending: nil)
    |> cancel_upload(:transcript, ref)
    |> send_next()
  end

  def cancel(socket, ref) do
    socket = update(socket, :unsent, fn entries -> Enum.reject(entries, &(&1.ref == ref)) end)
    here? = Enum.any?(socket.assigns.uploads.transcript.entries, &(&1.ref == ref))
    if here?, do: cancel_upload(socket, :transcript, ref), else: socket
  end

  @doc "What the machine said of the file that was on its way. The next one follows."
  def answered(%{assigns: %{sending: %{client_name: name} = entry}} = socket, answer) do
    instance = socket.assigns.instance
    consume_uploaded_entry(socket, entry, fn _meta -> {:ok, :sent} end)

    {kind, text} =
      case answer do
        {:ok, {:ok, %{"said" => said}}} when is_binary(said) ->
          {:info, said}

        {:ok, {:error, {:refused, why}}} ->
          {:error, why}

        {:ok, {:error, :offline}} ->
          {:error, "#{instance} is out of reach, so #{name} was not saved."}

        {:ok, {:error, :not_found}} ->
          {:error, "#{name} was not saved."}

        _late ->
          {:error,
           "#{instance} did not answer. Look at its sources before you upload #{name} again."}
      end

    socket |> assign(sending: nil) |> put_flash(kind, text) |> send_next()
  end

  # A file that the owner took back while it was on its way.
  def answered(socket, _answer), do: socket
end
