defmodule Ontic.Bw.Changes do
  @moduledoc """
  What the owner changes on a ticket: closing and reopening with an Undo, the words for a
  change bw refuses, and every change by name for a linked machine's page
  (ontic.web.shell.req.linked_ticket_writes).
  """
  alias Ontic.Bw

  @links [links: false]
  @fields ~w(title description priority type status assignee due defer parent)a
  @create_fields @fields -- [:status, :assignee]
  @kinds ~w(create edit comment label dependency close reopen defer undefer undo)a

  @typedoc "What Undo needs: the ticket as the change left it, and what the change took away."
  @type checkpoint :: %{String.t() => String.t() | nil}

  @doc "The change `name` stands for, or nil."
  @spec kind(term()) :: atom() | nil
  def kind(name), do: Enum.find(@kinds, &(Atom.to_string(&1) == name))

  @doc "The fields of a new ticket and of an edit, from a form."
  @spec attrs(map(), :create | :edit) :: map()
  def attrs(params, kind) do
    fields = if kind == :create, do: @create_fields, else: @fields

    attrs =
      for key <- fields,
          value = params[Atom.to_string(key)],
          is_binary(value),
          into: %{},
          do: {key, value}

    # The board update treats an empty string as an omitted flag. Empty chardata sends an
    # explicit empty description.
    if kind == :edit and attrs[:description] == "",
      do: %{attrs | description: []},
      else: attrs
  end

  @doc "Makes one change as the owner. `params` holds what its form holds."
  @spec run(atom(), Path.t(), String.t() | nil, map()) :: {:ok, map()} | {:error, term()}
  def run(:create, path, _id, params) do
    attrs = params |> attrs(:create) |> Map.put(:labels, texts(params["labels"]))
    Bw.create(:owner, path, attrs, @links)
  end

  def run(:edit, path, id, params),
    do: Bw.update(:owner, path, id, attrs(params, :edit), @links)

  def run(:comment, path, id, params), do: Bw.comment(:owner, path, id, params["text"], @links)

  def run(:label, path, id, params),
    do: Bw.label(:owner, path, id, texts(params["add"]), texts(params["remove"]), @links)

  # `other` blocks the ticket, or the ticket blocks it.
  def run(:dependency, path, id, %{"action" => action, "side" => side, "other" => other})
      when action in ["add", "remove"] and side in ["blocker", "blocked"] do
    {blocker, blocked} = if side == "blocker", do: {other, id}, else: {id, other}

    if action == "add",
      do: Bw.dep_add(:owner, path, blocker, blocked, @links),
      else: Bw.dep_remove(:owner, path, blocker, blocked, @links)
  end

  def run(:dependency, _path, _id, _params), do: {:error, "Name a ticket and its side."}
  def run(:defer, path, id, params), do: Bw.defer(:owner, path, id, params["until"], @links)
  def run(:undefer, path, id, _params), do: Bw.undefer(:owner, path, id, @links)
  def run(:close, path, id, params), do: reversible(:close, path, id, params["reason"])
  def run(:reopen, path, id, _params), do: reversible(:reopen, path, id, nil)
  def run(:undo, path, id, params), do: undo(path, id, params)

  defp texts(values) when is_list(values), do: Enum.filter(values, &is_binary/1)
  defp texts(_none), do: []

  @doc "Closes or reopens, and answers the `checkpoint` for Undo and how many tickets it `unblocked`."
  @spec reversible(:close | :reopen, Path.t(), String.t(), String.t() | nil) ::
          {:ok, %{checkpoint: checkpoint() | nil, unblocked: non_neg_integer()}}
          | {:error, term()}
  def reversible(kind, path, id, reason) do
    with {:ok, before} <- Bw.show(:owner, path, id, @links),
         {:ok, result} <- close_or_reopen(kind, path, id, reason) do
      ticket = if kind == :close, do: result.ticket, else: result

      checkpoint =
        if is_map(ticket) do
          %{
            "action" => Atom.to_string(kind),
            "assignee" => before["assignee"],
            "reason" => before["close_reason"],
            "version" => version(ticket)
          }
        end

      {:ok, %{checkpoint: checkpoint, unblocked: length(result[:unblocked] || [])}}
    end
  end

  @doc "Takes a close or a reopen back, unless the ticket changed since."
  @spec undo(Path.t(), String.t(), checkpoint()) :: {:ok, map()} | {:error, term()}
  def undo(path, id, %{"action" => action, "version" => expected} = checkpoint) do
    with {:ok, current} <- Bw.show(:owner, path, id, @links),
         true <- version(current) == expected do
      case action do
        "close" ->
          Bw.reopen(:owner, path, id, [restore_assignee: checkpoint["assignee"]] ++ @links)

        "reopen" ->
          close_or_reopen(:close, path, id, checkpoint["reason"])
      end
    else
      false -> {:error, :changed_since}
      error -> error
    end
  end

  defp close_or_reopen(:close, path, id, reason),
    do: Bw.close(:owner, path, id, [reason: reason] ++ @links)

  defp close_or_reopen(:reopen, path, id, _reason), do: Bw.reopen(:owner, path, id, @links)

  # The ticket holds when it was last changed, so its digest is its version.
  defp version(ticket),
    do: :crypto.hash(:sha256, Jason.encode!(ticket)) |> Base.url_encode64(padding: false)

  @doc "How to correct a change that a rule of bw refused, or nil when it failed for another reason."
  @spec refusal(atom(), term()) :: String.t() | nil
  def refusal(kind, reason)
      when kind in [:create, :edit, :defer] and is_binary(reason) do
    cond do
      Regex.match?(~r/\A(?:bw \w+ failed \(exit \d+\):\s*)?error: invalid date\b/, reason) ->
        "Enter a date in YYYY-MM-DD format."

      reason == "title cannot start with a dash." ->
        "Start the title with something other than a dash."

      reason == "title is required." ->
        "Enter a title."

      String.starts_with?(reason, "Not a label: ") ->
        label_refusal()

      reason in [
        "Use close to close a ticket.",
        "Use reopen to reopen a closed ticket.",
        "Use undefer to clear the defer date and reopen.",
        "Name a field to update."
      ] ->
        reason

      true ->
        nil
    end
  end

  def refusal(:label, "Not a label: " <> _), do: label_refusal()
  def refusal(:label, "Name a label to add or remove." = reason), do: reason
  def refusal(:comment, "Write a comment first." = reason), do: reason

  def refusal(:dependency, reason) when is_binary(reason) do
    if Regex.match?(~r/(?:\A|:\s*)error: [^\n]*(?:cycle|circular)/i, reason),
      do: "Choose a different ticket. This dependency would create a cycle."
  end

  def refusal(_kind, _reason), do: nil

  defp label_refusal do
    ~s(Start each label with a letter A to Z or a digit. After that, you can also use ":", ".", "_" and "-". For example, use needs-review.)
  end
end
