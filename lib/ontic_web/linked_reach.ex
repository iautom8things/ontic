defmodule OnticWeb.LinkedReach do
  @moduledoc """
  The part of a linked machine's settings about its own links (ontic.web.shell.req.linked_settings):
  the machines it is linked to, its messages for them that did not arrive, and the workers there it
  watches. The owner unlinks, retries and cancels from here.

  `OnticWeb.LinkedSettings` carries it. A link for one domain hears of nothing that another domain
  has a part in. What a message says stays on its machine, as do the keys and the addresses of its
  links.
  """
  alias Ontic.Domains
  alias Ontic.Fleet.{Links, Outbox, RemoteNotify, SshWords, Store}
  alias Ontic.Paths

  @domains [:work, :personal]
  @gone "That is not there any more."

  @type link :: %{
          name: String.t(),
          domains: [Domains.domain()],
          you?: boolean(),
          seen: String.t()
        }
  @type t :: %{links: [link()], messages: [map()], watches: [map()]}

  ## The machine that answers

  @doc """
  What this machine tells `asker`, over a link with `only` one domain or, with nil, both. A machine
  can have another name here than it gives itself, so the answer marks its link as `you`.
  """
  @spec answer(Domains.domain() | nil, String.t() | nil) :: map()
  def answer(only, asker) do
    %{
      "links" => Enum.map(links(only), &link_json(&1, asker)),
      "messages" => Enum.map(messages(only), &message_json/1),
      "watches" => Enum.map(watches(only), &watch_json/1)
    }
  end

  defp links(only), do: Enum.filter(Store.list(), &within?(&1.allowed_domains, only))
  defp messages(only), do: Enum.filter(Outbox.unsent(), &(only in [nil, &1.sender_domain]))
  defp watches(only), do: Enum.filter(RemoteNotify.list_active(), &(only in [nil, &1.domain]))

  defp within?(_domains, nil), do: true
  defp within?(domains, only), do: Enum.map(domains, &to_string/1) == [to_string(only)]

  defp link_json(peer, asker) do
    %{
      "name" => peer.name,
      "domains" => peer.allowed_domains,
      "you" => peer.name == asker,
      "seen" => seen(peer)
    }
  end

  defp seen(peer), do: Enum.map_join([peer.name | peer.allowed_domains], " ", &to_string/1)

  defp message_json(row) do
    row
    |> Map.take(~w(id status sender_name sender_domain target_instance target_ref target_name
        attempts next_attempt_at expires_at inserted_at updated_at)a)
    |> Map.new(fn {field, value} -> {to_string(field), value} end)
    |> Map.put("last_error", error(row.last_error, row.target_instance))
  end

  # A line of ssh names the user, the address and the key file.
  defp error("" <> _ = text, name) do
    away = "Ontic could not reach #{name}"

    case String.split(text, away <> ": ", parts: 2) do
      ["", why] -> if SshWords.own?(why, name), do: text, else: away <> "."
      _other -> Paths.names_only(text)
    end
  end

  defp error(nil, _name), do: nil

  defp watch_json(watch) do
    watch
    |> Map.take(~w(id peer ticket_ref domain last_state inserted_at updated_at)a)
    |> Map.new(fn {field, value} -> {to_string(field), value} end)
  end

  @doc "One change of the owner over a link with `only` one domain, or nil when `set` is none of these."
  @spec run(map(), Domains.domain() | nil) :: :ok | {:error, String.t()} | :stale | nil
  def run(%{"set" => "retry", "id" => id}, only),
    do: with(%{} <- message(id, only), do: done(Outbox.retry_now(id)))

  def run(%{"set" => "cancel", "id" => id}, only),
    do: with(%{} <- message(id, only), do: done(Outbox.cancel(id)))

  def run(%{"set" => "unwatch", "peer" => peer, "ref" => ref}, only) do
    if Enum.any?(watches(only), &(&1.peer == peer and &1.ticket_ref == ref)),
      do: done({:ok, RemoteNotify.cancel(peer, ref)}),
      else: {:error, @gone}
  end

  def run(%{"set" => "unlink", "name" => name, "seen" => seen}, only) do
    case Enum.find(links(only), &(&1.name == name)) do
      nil -> {:error, @gone}
      peer -> if seen(peer) == seen, do: Links.remove(name), else: :stale
    end
  end

  def run(%{"set" => "relink", "name" => name}, only) when is_binary(name) do
    case Links.removed(name) do
      nil -> {:error, "Ontic no longer has a copy of this link. Link the machine again."}
      domains -> if within?(domains, only), do: Links.restore(name), else: {:error, @gone}
    end
  end

  def run(_params, _only), do: nil

  defp message(id, only),
    do: Enum.find(messages(only), &(&1.id == id)) || {:error, "That message is no longer queued."}

  defp done({:ok, _what}), do: :ok
  defp done({:error, why}), do: {:error, why}

  ## The machine that asks

  @doc "What another machine told, or nil from an older Ontic."
  @spec parsed(term()) :: t() | nil
  def parsed(%{"links" => links, "messages" => messages, "watches" => watches})
      when is_list(links) and is_list(messages) and is_list(watches) do
    %{
      links:
        for(
          %{"name" => "" <> _ = name, "seen" => "" <> _ = seen} = link <- links,
          do: %{
            name: name,
            seen: seen,
            you?: link["you"] == true,
            domains: for(d <- List.wrap(link["domains"]), domain = domain(d), do: domain)
          }
        ),
      messages: for(%{"id" => "" <> _} = row <- messages, one = message(row), do: one),
      watches: for(%{"id" => "" <> _, "peer" => "" <> _} = row <- watches, do: watch(row))
    }
  end

  def parsed(_older), do: nil

  defp message(%{"target_instance" => "" <> _ = instance} = row) do
    %{
      id: row["id"],
      status: Enum.find([:queued, :expired, :failed], :queued, &(to_string(&1) == row["status"])),
      sender_name: word(row["sender_name"]),
      sender_domain: domain(row["sender_domain"]),
      target_instance: instance,
      target_ref: word(row["target_ref"]),
      target_name: word(row["target_name"]),
      attempts: if(is_integer(row["attempts"]), do: row["attempts"], else: 0),
      next_attempt_at: time(row["next_attempt_at"]),
      expires_at: time(row["expires_at"]),
      inserted_at: time(row["inserted_at"]) || DateTime.utc_now(),
      updated_at: time(row["updated_at"]),
      last_error: word(row["last_error"])
    }
  end

  defp message(_row), do: nil

  defp watch(row) do
    %{
      id: row["id"],
      peer: row["peer"],
      ticket_ref: word(row["ticket_ref"]),
      domain: domain(row["domain"]),
      last_state: word(row["last_state"]),
      inserted_at: time(row["inserted_at"]) || DateTime.utc_now(),
      updated_at: time(row["updated_at"])
    }
  end

  defp domain(name), do: Enum.find(@domains, &(to_string(&1) == name))
  defp word(word), do: if(is_binary(word) and word != "", do: word)

  defp time("" <> _ = text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
