defmodule Ontic.Search.Linked do
  @moduledoc """
  What was said on this machine that a linked one searches for
  (ontic.web.shell.req.palette_linked_messages). `OnticWeb.Peer.ReadController` answers with it,
  and `Ontic.Fleet.Line` to a machine that this one holds a stream open to, so it names nothing
  that holds a key.
  """
  alias Ontic.Agents.Icon
  alias Ontic.Projects.Shared
  alias Ontic.Search.Transcripts

  # A conversation may take this long again after it, and the machine that asks waits 6 s.
  @read_ms 2_500
  # An answer over the line has a size, and a common word is in every conversation. The hits
  # after these come without the longer text of a preview.
  @whole 100

  @type domain :: :work | :personal

  @doc """
  Answers one search of the machine `peer`, whose link serves `domains`: the `hits`, how many
  conversations are `left` or `failed`, and `next`, the `from` that reads on. `params` holds the
  words `q`, one domain or none in `domains`, `from`, and `reader`, the page over there. One page
  reads once at a time here. An older release names none.
  """
  @spec answer(String.t() | nil, [domain()], map()) :: map()
  def answer(peer, domains, params) do
    query = if is_binary(params["q"]), do: params["q"], else: ""
    one = with([only] <- domains, do: only, else: (_both_or_none -> nil))
    opts = [deadline_ms: @read_ms, from: from(params["from"]), reader: reader(peer, params)]

    found =
      case asked(domains, params["domains"]) do
        [] -> %{hits: [], left: 0, failed: 0, next: nil}
        [domain] -> Transcripts.scan(query, domain, [shared: one != nil] ++ opts)
        _both -> Transcripts.scan(query, nil, opts)
      end

    unnamed = Shared.unnamed(one, for(%{agent: %{id: id}} <- found.hits, do: id))
    {whole, more} = found.hits |> Enum.map(&hit(&1, one, unnamed)) |> Enum.split(@whole)

    %{
      "hits" => whole ++ Enum.map(more, &Map.drop(&1, ["text", "asked"])),
      "left" => found.left,
      "failed" => found.failed,
      "next" => found.next
    }
  end

  defp asked(domains, name) when name in ["work", "personal"],
    do: Enum.filter(domains, &(Atom.to_string(&1) == name))

  defp asked(domains, _both_or_none), do: domains

  defp reader(peer, %{"reader" => "" <> page}) when byte_size(page) in 1..100, do: {peer, page}
  defp reader(_peer, _params), do: nil

  # The conversations an earlier answer already read.
  defp from(n) when is_integer(n) and n > 0, do: n

  defp from(text) when is_binary(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 -> n
      _other -> 0
    end
  end

  defp from(_none), do: 0

  defp hit(hit, one, unnamed) do
    named? = hit.agent == nil or hit.agent.id not in unnamed
    {name, agent} = Transcripts.names(hit, named?)

    # An agent's own chat is found by the agent's short name, so there the session opens.
    {place, id} =
      if not named? and hit.place == {:chat, hit.agent.slug},
        do: {:session, hit.session.id},
        else: hit.place

    %{
      "place" => place,
      "id" => id,
      "name" => name,
      "agent" => agent,
      "domain" => one || hit.session.domain,
      "mark" => mark(hit.worker || hit.agent),
      "snippet" => hit.snippet,
      "whole" => hit.whole,
      "at" => hit.at,
      "text" => hit.text,
      "by" => hit.by,
      "asked" => hit.asked,
      "turn" => hit.turn,
      "turn_session" => hit.turn_session,
      "project" => hit.project && hit.project.name
    }
  end

  defp mark(nil), do: nil

  defp mark(of) do
    with %{shape: shape, hue: hue} <- Icon.mark_for(of),
         do: %{"shape" => shape, "hue" => hue},
         else: (_tile -> nil)
  end
end
