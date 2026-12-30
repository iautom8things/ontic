defmodule Ontic.Holds.Delivery do
  @moduledoc """
  Claim a local draft once before any IO. Only the process that inserted the
  intent may send it. Boot and subsequent passes only read recipient receipts.
  """
  use GenServer
  use Ontic, :schema
  use Ontic.Ledger.Schema, system_only: [:receipt], agent_writable: [], topics: ["attention"]

  require Logger
  import Ecto.Query
  alias Ontic.{Ledger, Ontology, Repo}
  alias Ontic.Holds.{Draft, Hold}
  alias Ontic.Mcp.{Mounts, Transport}
  alias Ontic.Projects.Project

  schema "delivery_intents" do
    field :hold_id, Ecto.UUID
    field :receipt, :string
    timestamps()
  end

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl GenServer
  def init(opts) do
    if opts[:enabled] do
      Ontic.Env.adopt_callers(opts[:callers])
      {:ok, :reconciled, {:continue, :reconcile}}
    else
      :ignore
    end
  end

  @impl GenServer
  def handle_continue(:reconcile, state) do
    reconcile()
    _ = Ontic.Jobs.HoldDeliveryReconcile.reconcile_if_pending()
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(_message, state), do: {:noreply, state}

  def approve(%Hold{kind: :draft, backend: backend} = hold, actor) when backend != "mcpd" do
    # Refused before the claim, since a later boot never sends a claimed draft.
    with false <-
           Ontic.Application.quiet?() && {:error, "Ontic runs quiet, so it sends nothing."},
         {:ok, mount, tool, args} <- route(hold),
         true <- Transport.valid?(mount.transport) || {:error, :invalid_mount},
         {:ok, {_, intent}} <- claim(hold, actor) do
      deliver(hold, intent, mount, tool, args)
      {:ok, :decided}
    end
  end

  defp route(hold) do
    if hold.payload["kind"] in Draft.kinds() do
      {server, tool, args} = Draft.mcpd_call(hold)

      with {:ok, mount} <- Mounts.resolve(Draft.domain(hold), server, tool, hold.backend) do
        {:ok, mount, tool, args}
      end
    else
      {:error, :invalid_draft}
    end
  end

  defp claim(hold, actor) do
    Ledger.transact(actor, "Approved #{hold.ref} for delivery", fn _ ->
      query =
        from h in Hold,
          where: h.id == ^hold.id and h.backend == ^hold.backend,
          # The arguments were built from this version of the text.
          where: h.revision == ^hold.revision,
          where: ^Hold.waiting()

      case Repo.update_all(query,
             set: [status: :approved, decided_via: :ontic, updated_at: DateTime.utc_now()]
           ) do
        {1, _} ->
          Draft.clear_offers!(hold)
          {:ok, Repo.insert!(%__MODULE__{hold_id: hold.id})}

        _ ->
          {:error, :taken}
      end
    end)
  end

  def reconcile do
    from(i in __MODULE__,
      join: h in Hold,
      on: h.id == i.hold_id,
      where: is_nil(i.receipt) and h.status == :approved,
      order_by: [asc: h.n],
      select: {h, i}
    )
    |> Repo.all()
    |> Enum.each(&reconcile_one/1)
  end

  defp reconcile_one({hold, intent}) do
    case route(hold) do
      {:ok, mount, _, _} ->
        deliver(hold, intent, mount, mount.receipt, %{})

      {:error, reason} ->
        Logger.warning("Receipt lookup for #{hold.ref} skipped: #{inspect(reason)}")
    end
  rescue
    error -> Logger.warning("Receipt lookup for #{hold.ref} raised #{inspect(error.__struct__)}")
  catch
    :exit, _ -> Logger.warning("Receipt lookup for #{hold.ref} exited")
  end

  defp deliver(hold, %{id: id} = intent, mount, tool, args) do
    case Transport.call(mount.transport, tool, Map.put(args, "delivery_id", id)) do
      {:ok, %{"structuredContent" => %{"delivery_id" => ^id, "receipt" => receipt}}}
      when is_binary(receipt) and byte_size(receipt) in 1..512 ->
        if String.valid?(receipt) and not String.contains?(receipt, <<0>>) do
          sent = %{via: :ontic, at: intent.inserted_at, intent: intent, receipt: receipt}

          # A crash between settlement and linking must leave the intent recoverable.
          case Repo.transaction(fn ->
                 case Draft.sent!(hold, sent, notify: false) do
                   {:ok, delivered} ->
                     case link_receipt(delivered) do
                       {:error, reason} -> Repo.rollback(reason)
                       _ok -> delivered
                     end

                   :decided ->
                     :decided
                 end
               end) do
            {:ok, %Hold{} = delivered} ->
              Draft.notify_sent(delivered, sent)
              :ok

            other ->
              other
          end
        end

      {:ok, %{"structuredContent" => %{"delivery_id" => ^id, "status" => "failed"} = content}} ->
        reason = content["error"] || "the recipient reported delivery failure"
        Draft.failed!(hold, "You approved it, but local delivery failed: #{reason}.")

      {:error, reason} ->
        Logger.warning(
          "Local delivery call #{tool} for #{hold.ref} failed (#{inspect(reason)}); awaiting receipt reconciliation"
        )

        _ = Ontic.Jobs.HoldDeliveryReconcile.schedule(15)
        {:error, reason}

      other ->
        Logger.warning(
          "Local delivery call #{tool} for #{hold.ref} returned unexpected payload; awaiting receipt reconciliation"
        )

        _ = Ontic.Jobs.HoldDeliveryReconcile.schedule(15)
        other
    end
  end

  defp link_receipt(%Hold{project_id: nil}), do: :ok
  defp link_receipt(%Hold{payload: %{"kind" => "selftest"}}), do: :ok

  defp link_receipt(hold) do
    with %Project{node_id: id} = project when is_binary(id) <- Repo.get(Project, hold.project_id) do
      url = Draft.item_url(hold.ref)
      label = Draft.label(hold.payload["kind"])
      suffix = if hold.target in [nil, "", label], do: "", else: " to #{hold.target}"
      actor = {:system, :delivery}

      with {:ok, artifact} <-
             Ontology.create_node(actor, %{
               kind: "artifact",
               name: "#{label} #{hold.ref}#{suffix}",
               project_id: project.id,
               props: %{"hold" => hold.ref, "url" => url}
             }) do
        Ontology.assert(actor, %{
          subject_id: artifact.id,
          predicate: "belongs_to",
          object_id: id,
          project_id: project.id,
          sources: [%{kind: :artifact, locator: %{"hold_id" => hold.id}, url: url}]
        })
      end
    end
  end
end
