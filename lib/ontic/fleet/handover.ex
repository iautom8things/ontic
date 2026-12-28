defmodule Ontic.Fleet.Handover do
  @moduledoc """
  The owner's handover steps of a project on a linked machine, read and done from here
  (ontic.web.project.req.linked_handover). `OnticWeb.Peer.HandoverController` answers there.

  A step is sent once. After no answer it may still have worked, and a new read says so.
  """
  alias Ontic.Fleet.{Answer, Peer}

  @read_ms to_timeout(second: 10)
  # An import copies files of up to 2 GB there.
  @step_ms to_timeout(minute: 5)

  @doc "The questions, the archive, the files in Downloads, the sources and the acceptance runs there."
  @spec get(String.t(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def get(instance, slug), do: ask(instance, slug, method: :get, receive_timeout: @read_ms)

  @doc "Does one step there and answers what `get/2` does after it."
  @spec step(String.t(), String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def step(instance, slug, %{"step" => _step} = params),
    do: ask(instance, slug, method: :post, json: params, receive_timeout: @step_ms)

  defp ask(instance, slug, options) do
    options =
      [url: "/peer/v1/operator/projects/:slug/handover", path_params: [slug: slug]] ++ options

    with {:ok, req} <- Peer.rpc(instance),
         {:ok, %Req.Response{} = response} <-
           Req.request(req, [redirect: false, retry: false] ++ options) do
      read(response, instance)
    else
      {:error, %{reason: :timeout}} -> {:error, "#{instance} did not answer in time."}
      {:error, _dropped} -> {:error, "#{instance} is offline. Check its connection."}
    end
  end

  defp read(response, instance) do
    case {response.status, decode(response.body)} do
      {200, %{"questions" => %{}, "count" => count} = state} when is_integer(count) ->
        {:ok, state}

      {_refused, %{"error" => why}} when is_binary(why) ->
        {:error, Answer.named(why, instance)}

      {status, _none} when status >= 500 ->
        {:error, Answer.words(response)}

      {404, _no_route} ->
        {:error, "Update Ontic on #{instance} to do these steps from here."}

      _unreadable ->
        {:error, "#{instance} answered in a way Ontic could not read."}
    end
  end

  defp decode(%{} = body), do: body

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, json} -> json
      {:error, _why} -> nil
    end
  end
end
