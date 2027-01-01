defmodule Ontic.Pending.Over do
  @moduledoc """
  Settles the notes that tell of something that is over
  (ontic.attention.note_over). The reliability sweep runs it.

    * a disk has room again, or copying from a temporary machine goes on;
    * a thread took the answer after all;
    * a project rule is again as a patch expected it;
    * a loop of links is broken;
    * the quota that a backfill waited for is back;
    * a day went by since Ontic, or its database, started again;
    * the note was only a guess that a reply waits on the owner.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Attention, Pending, Repo}
  alias Ontic.Ontology.Fact
  alias Ontic.Pending.Item
  alias Ontic.Runtime.Inbox
  alias Ontic.Workers.Publish

  @day 86_400

  @doc "Settles what is over at `now` and answers how many that were."
  @spec settle(DateTime.t()) :: non_neg_integer()
  def settle(now) do
    open =
      Repo.all(from i in Item, where: i.kind == :report and i.status == :open)
      |> Enum.filter(&is_binary(&1.refs["about"]))

    taken = taken(open)

    settled =
      for item <- open,
          receipt = receipt(item, now, taken),
          {:ok, _item} <- [Pending.settle({:system, :runtime}, item.id, receipt)],
          do: item.id

    if settled != [], do: Attention.broadcast()
    length(settled)
  end

  defp receipt(%Item{refs: %{"about" => "low_disk"} = refs}, _now, _taken),
    do: if(refs["over"], do: "The disk has room again.")

  defp receipt(%Item{refs: %{"about" => "copies_paused"} = refs}, _now, _taken),
    do: if(refs["over"], do: "Copying goes on.")

  defp receipt(%Item{refs: %{"about" => "undelivered", "message_id" => id}}, _now, taken),
    do: if(id in taken, do: "A thread took it after all.")

  defp receipt(%Item{refs: %{"about" => "patch_rule_changed"}} = item, _now, _taken),
    do: if(Publish.expected?(item), do: "The rule is again as the patch expected it.")

  defp receipt(%Item{refs: %{"about" => "loop", "fact_refs" => refs}}, _now, _taken),
    do: if(broken?(refs), do: "The loop is broken.")

  defp receipt(%Item{refs: %{"about" => "quota", "reset_at" => at}}, now, _taken),
    do: if(past?(at, now), do: "The quota is back.")

  defp receipt(%Item{refs: %{"about" => about}, inserted_at: at}, now, _taken)
       when about in ["restart_storm", "database_started"],
       do: if(DateTime.diff(now, at) >= @day, do: "A day went by since.")

  # From a release that showed what Ontic only guessed (ontic.attention.left_waiting).
  defp receipt(%Item{refs: %{"about" => "waits"}}, _now, _taken),
    do: "Ontic asks the agent instead."

  defp receipt(_item, _now, _taken), do: nil

  defp taken(items) do
    case for(%Item{refs: %{"about" => "undelivered", "message_id" => id}} <- items, do: id) do
      [] -> []
      ids -> Repo.all(from r in Inbox.Row, where: r.message_id in ^ids, select: r.message_id)
    end
  end

  # Without one of its links there is no loop.
  defp broken?(refs) do
    standing =
      from f in Fact, where: f.ref in ^refs and is_nil(f.retired_at) and f.status != :replaced

    Repo.aggregate(standing, :count) < length(refs)
  end

  defp past?(at, now) do
    case DateTime.from_iso8601(at || "") do
      {:ok, at, _offset} -> DateTime.before?(at, now)
      _none -> false
    end
  end
end
