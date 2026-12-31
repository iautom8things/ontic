defmodule OnticWeb.MemoryLive do
  @moduledoc """
  Global ontology and memory explorer at `/memory`.

  Shows standing facts, decisions, people, and schema (approved and proposed
  kinds and link kinds) across all projects and global memory. Supports
  filtering, inline fact inspection (`FactComponents.fact_panel/1`), owner
  schema approvals, and direct fact/decision authoring through
  `OnticWeb.Components.FactAuthorSheet` with Undo toasts.
  """
  use OnticWeb, :live_view
  require Logger

  import Ecto.Query, only: [from: 2, where: 3, order_by: 3, limit: 2, preload: 3]
  import Ontic.Repo.Dialect, only: [matches: 2]
  import OnticWeb.FactComponents
  import OnticWeb.ProjectComponents, only: [day: 1]

  import OnticWeb.ShellComponents,
    only: [badge: 1, lamp: 1, linked_machines: 0, not_listed: 1, page: 1, page_head: 1]

  alias Ontic.{
    Attention,
    Context,
    Files,
    Ledger,
    Ontology,
    Pending,
    People,
    Projects,
    Repo,
    Stamp
  }

  alias Ontic.Ontology.{Fact, Kind, LinkKind, Node, Resolver}
  alias OnticWeb.{FactComponents, Glyphs, ObjectComponents}
  alias OnticWeb.Components.{FactAuthorSheet, MergeSheet}
  alias OnticWeb.ProjectLive.Facts

  @tabs ~w(facts decisions people schema)
  @reviews ~w(confirmed needs_review conflict put_away)
  @page_size 50
  @toast_ms 30_000
  @ledger_coalesce_ms 150
  @relevant_tables ~w(facts fact_derivations fact_sources sources conflicts nodes kinds link_kinds projects pending_items accounts)

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, "ontology")
    end

    {:ok,
     socket
     |> assign(
       loaded?: connected?(socket),
       loading?: connected?(socket),
       tab: "facts",
       q: "",
       domain: focus_domain(socket.assigns[:domain_focus]),
       project_filter: "",
       kind_filter: "",
       review_filter: "",
       subject_filter: nil,
       subject_label: nil,
       merging?: false,
       fact_ref: nil,
       projects: [],
       projects_by_id: %{},
       glyphs: %{},
       labels: %{},
       approved_kinds: [],
       approved_link_kinds: [],
       rows_count: 0,
       rows_total: 0,
       rows_cursor: nil,
       rows_more?: false,
       tab_counts: %{facts: 0, decisions: 0, people: 0},
       has_source?: false,
       failed?: false,
       people: [],
       people_total: 0,
       people_cursor: nil,
       people_more?: false,
       schema: empty_schema(),
       panel: nil,
       correcting: nil,
       combining: nil,
       fact_toast: nil,
       author_sheet: nil,
       ctx: nil,
       filter_form: filter_form(%{})
     )
     |> init_memory_stream()
     |> put_private(:memory_view, %{
       tab_key: nil,
       panel_key: nil,
       ref_loaded?: false,
       dirty?: false
     })
     |> put_private(:row_index, %{})
     |> put_private(:memory_pin_refs, %{})
     |> put_private(:ledger_coalesce, nil)
     |> put_private(:skip_ledger_broadcast, false)}
  end

  defp init_memory_stream(%{private: %{lifecycle: _}} = socket) do
    socket
    |> stream_configure(:rows, dom_id: &"fact-row-#{&1.fact.ref}")
    |> stream(:rows, [])
  end

  defp init_memory_stream(socket), do: socket

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @tabs, do: params["tab"], else: "facts"
    q = if is_binary(params["q"]), do: params["q"], else: ""

    domain =
      cond do
        params["domain"] in ["work", "personal"] -> params["domain"]
        Map.has_key?(params, "domain") -> ""
        true -> focus_domain(socket.assigns[:domain_focus])
      end

    project_filter = if is_binary(params["project"]), do: params["project"], else: ""
    kind_filter = if is_binary(params["kind"]), do: params["kind"], else: ""
    review_filter = if params["review"] in @reviews, do: params["review"], else: ""
    subject_filter = parse_uuid(params["subject"])
    fact_ref = if is_binary(params["fact"]) and params["fact"] != "", do: params["fact"]

    tab_key = {tab, q, domain, project_filter, kind_filter, review_filter, subject_filter}
    panel_key = fact_ref
    state = socket.private.memory_view
    panel_changed? = panel_key != state.panel_key

    socket =
      socket
      |> assign(
        tab: tab,
        q: q,
        domain: domain,
        project_filter: project_filter,
        kind_filter: kind_filter,
        review_filter: review_filter,
        subject_filter: subject_filter,
        merging?: subject_filter != nil and params["merge"] == "1",
        fact_ref: fact_ref,
        filter_form:
          filter_form(%{
            "q" => q,
            "domain" => domain,
            "project" => project_filter,
            "kind" => kind_filter,
            "review" => review_filter
          })
      )
      |> then(fn s ->
        if panel_changed?, do: assign(s, correcting: nil, combining: nil, ctx: nil), else: s
      end)

    socket =
      cond do
        not connected?(socket) ->
          socket

        tab_key != state.tab_key ->
          socket
          |> put_private(:memory_view, %{
            state
            | tab_key: tab_key,
              panel_key: panel_key,
              dirty?: false
          })
          |> assign(
            loaded?: true,
            loading?: true,
            rows_cursor: nil,
            rows_more?: false,
            people_cursor: nil,
            people_more?: false
          )
          |> then(fn s ->
            if state.ref_loaded? and not is_nil(panel_key),
              do: load_panel(s),
              else: assign(s, panel: nil)
          end)
          |> start_memory_async(tab_key, not state.ref_loaded?)

        state.dirty? ->
          socket
          |> put_private(:memory_view, %{state | panel_key: panel_key, dirty?: false})
          |> reload_all()

        panel_changed? ->
          socket
          |> put_private(:memory_view, %{state | panel_key: panel_key})
          |> select_rows(state.panel_key)
          |> load_panel()

        true ->
          socket
      end

    {:noreply, socket}
  end

  ## Events

  @impl Phoenix.LiveView
  def handle_event("switch-tab", %{"tab" => tab}, socket) when tab in @tabs do
    {:noreply,
     push_patch(socket,
       to:
         memory_href(socket.assigns, %{
           "tab" => tab,
           "kind" => nil,
           "subject" => nil,
           "fact" => nil
         })
     )}
  end

  def handle_event("switch-tab", _params, socket), do: {:noreply, socket}

  def handle_event("filter", %{"filters" => params}, socket) do
    changes = %{
      "q" => blank_nil(params["q"]),
      "domain" => params["domain"] || "",
      "project" => blank_nil(params["project"]),
      "kind" => blank_nil(params["kind"]),
      "review" => blank_nil(params["review"]),
      "fact" => nil
    }

    {:noreply, push_patch(socket, to: memory_href(socket.assigns, changes))}
  end

  def handle_event("filter", _params, socket), do: {:noreply, socket}

  def handle_event("clear-filters", _params, socket) do
    {:noreply,
     push_patch(socket,
       to:
         memory_href(socket.assigns, %{
           "q" => nil,
           "domain" => "",
           "project" => nil,
           "kind" => nil,
           "review" => nil,
           "subject" => nil,
           "fact" => nil
         })
     )}
  end

  def handle_event("clear-subject", _params, socket) do
    {:noreply, push_patch(socket, to: memory_href(socket.assigns, %{"subject" => nil}))}
  end

  def handle_event("load-more", _params, %{assigns: %{tab: tab}} = socket)
      when tab in ["facts", "decisions"] do
    case socket.assigns.rows_cursor do
      nil ->
        {:noreply, socket}

      cursor ->
        ctx = memory_load_ctx(socket)
        %{rows: more, cursor: next_cursor, more?: more?} = fetch_facts_page(ctx, cursor)
        index = Map.merge(socket.private.row_index, Map.new(more, &{&1.fact.ref, &1}))

        {:noreply,
         socket
         |> put_private(:row_index, index)
         |> assign(
           rows_count: socket.assigns.rows_count + length(more),
           rows_cursor: next_cursor,
           rows_more?: more?
         )
         |> stream(:rows, more)}
    end
  end

  def handle_event("load-more", _params, %{assigns: %{tab: "people"}} = socket) do
    case socket.assigns.people_cursor do
      nil ->
        {:noreply, socket}

      cursor ->
        ctx = memory_load_ctx(socket)
        %{people: more, cursor: next_cursor, more?: more?} = fetch_people_page(ctx, cursor)

        {:noreply,
         assign(socket,
           people: socket.assigns.people ++ more,
           people_cursor: next_cursor,
           people_more?: more?
         )}
    end
  end

  def handle_event("load-more", _params, socket), do: {:noreply, socket}

  def handle_event("open-author", params, socket) do
    mode = if params["mode"] == "decision", do: :decision, else: :fact

    project_id =
      if socket.assigns.project_filter not in ["", "global"],
        do: socket.assigns.project_filter,
        else: ""

    {:noreply,
     assign(socket,
       author_sheet: %{
         mode: mode,
         project_id: project_id,
         reset_token: System.unique_integer([:positive])
       }
     )}
  end

  ## Context menus

  def handle_event("ctx_open", %{"row" => "fact-row-" <> ref} = params, socket) do
    ctx =
      with %{fact: fact, href: path} <- Map.get(socket.private.row_index, ref) do
        items =
          [
            %{label: "Open fact", icon: "hero-arrow-right-mini", patch: path},
            %{label: "Copy fact reference", icon: "hero-document-duplicate-mini", copy: fact.ref},
            merge_item(fact.subject_id)
          ] ++
            if fact[:project_slug] do
              [
                %{
                  label: "Open project",
                  icon: "hero-folder-mini",
                  navigate: "/projects/" <> fact.project_slug
                }
              ]
            else
              []
            end

        build_row_ctx(params, "Fact actions", items)
      end

    {:noreply, assign(socket, ctx: ctx)}
  end

  def handle_event("ctx_open", %{"row" => "person-row-" <> id} = params, socket) do
    ctx =
      with %{person: person, href: path} <-
             Enum.find(socket.assigns.people, &(&1.person.id == id)) do
        build_row_ctx(params, person.name, [
          %{label: "Show facts", icon: "hero-arrow-right-mini", patch: path},
          %{label: "Copy name", icon: "hero-document-duplicate-mini", copy: person.name},
          merge_item(person.id)
        ])
      end

    {:noreply, assign(socket, ctx: ctx)}
  end

  def handle_event("ctx_open", _params, socket), do: {:noreply, socket}
  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, ctx: nil)}

  ## Fact panel actions

  def handle_event("confirm", %{"ref" => ref}, socket) do
    with {:ok, fact} <- fetch_fact(ref),
         {:ok, confirmed} <- Ontology.confirm(:owner, fact.id) do
      change_id = Facts.last_change(confirmed.id)

      {:noreply,
       socket
       |> mark_own_write()
       |> toast("Confirmed.", change_id, :change)
       |> reload_all()}
    else
      error -> {:noreply, refused(socket, error)}
    end
  end

  def handle_event("correct", %{"ref" => ref}, socket) do
    case socket.assigns.panel do
      %{fact: %{ref: ^ref} = fact} ->
        {:noreply,
         assign(socket, correcting: to_form(%{"value" => Facts.value(fact)}, as: :correction))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("cancel-correct", _params, socket),
    do: {:noreply, assign(socket, correcting: nil)}

  def handle_event("save-correction", %{"correction" => %{"value" => value}}, socket) do
    value = String.trim(value)

    case {socket.assigns.panel, value} do
      {%{fact: fact}, text} when text != "" ->
        with {:ok, new} <- corrected_attrs(fact, text),
             {:ok, %{fact: saved, corrected: old}} <- change_value(fact, new) do
          change_id = Facts.last_change(old.id)

          label =
            if fact.predicate == "agreement",
              do: "Saved decision change.",
              else: "Corrected to #{text}."

          {:noreply,
           socket
           |> assign(correcting: nil)
           |> mark_own_write()
           |> toast(label, change_id, :change, {saved.ref, fact.ref})
           |> patch_after_write(%{"fact" => saved.ref})}
        else
          error -> {:noreply, refused(socket, error)}
        end

      _ ->
        {:noreply, put_flash(socket, :error, "Write a value first, or cancel.")}
    end
  end

  def handle_event("override", %{"ref" => ref}, socket) do
    with {:ok, fact} <- fetch_fact(ref),
         {:ok, restored} <- Ontology.override(:owner, fact.id) do
      change_id = Facts.last_change(restored.id)

      {:noreply,
       socket
       |> mark_own_write()
       |> toast("Restored your earlier value.", change_id, :change, {restored.ref, fact.ref})
       |> patch_after_write(%{"fact" => restored.ref})}
    else
      error -> {:noreply, refused(socket, error)}
    end
  end

  def handle_event("retract", %{"ref" => ref}, socket) do
    with {:ok, fact} <- fetch_fact(ref),
         {{:ok, %{fact: _retracted}}, [change | _]} <-
           Ledger.collect(fn -> retire_value(fact) end) do
      label = if fact.predicate == "agreement", do: "Retired decision.", else: "Retracted."

      {:noreply,
       socket
       |> assign(correcting: nil)
       |> mark_own_write()
       |> toast(label, change.id, :change)
       |> patch_after_write(%{"fact" => nil})}
    else
      {:error, _} = error -> {:noreply, refused(socket, error)}
      {error, _changes} -> {:noreply, refused(socket, error)}
      error -> {:noreply, refused(socket, error)}
    end
  end

  def handle_event("conflict-keep", %{"item" => item_id, "side" => side}, socket) do
    case Attention.resolve_conflict(item_id, side) do
      {:ok, %{change_id: change_id}} ->
        {:noreply,
         socket
         |> assign(combining: nil)
         |> mark_own_write()
         |> toast("Resolved the conflict.", change_id, :change)
         |> reload_all()}

      error ->
        {:noreply, refused(socket, error)}
    end
  end

  def handle_event(
        "conflict-combine",
        _params,
        %{assigns: %{panel: %{conflict_card: %{draft: draft}}}} = socket
      )
      when is_binary(draft) do
    {:noreply, assign(socket, combining: draft)}
  end

  def handle_event("conflict-combine", _params, socket), do: {:noreply, socket}

  def handle_event("conflict-edit", %{"text" => text}, socket),
    do: {:noreply, assign(socket, combining: text)}

  def handle_event("conflict-cancel", _params, socket),
    do: {:noreply, assign(socket, combining: nil)}

  def handle_event("conflict-save", %{"item" => item_id, "text" => text}, socket) do
    case Attention.combine_conflict(item_id, text) do
      {:ok, %{change_id: change_id, fact: fact}} ->
        {:noreply,
         socket
         |> assign(combining: nil)
         |> mark_own_write()
         |> toast("Combined the conflict.", change_id, :change)
         |> patch_after_write(%{"fact" => fact.ref})}

      error ->
        {:noreply, refused(socket, error)}
    end
  end

  def handle_event("retry-fact-history", _params, socket) do
    {:noreply, load_history(socket)}
  end

  ## Schema tab actions

  def handle_event("approve-kind", %{"key" => key}, socket) do
    case Ontology.approve_kind(:owner, key) do
      {:ok, kind} ->
        change_id = last_schema_change("kinds", kind.id)

        {:noreply,
         socket
         |> mark_own_write()
         |> toast("Approved kind #{kind.label}.", change_id, :change)
         |> load_reference()
         |> load_tab()}

      error ->
        {:noreply, refused(socket, error)}
    end
  end

  def handle_event("reject-kind", %{"key" => key}, socket) do
    case Repo.get_by(Kind, key: key, status: :proposed) do
      nil ->
        {:noreply, put_flash(socket, :error, "That kind proposal is no longer waiting.")}

      kind ->
        settle_proposals("kind_key", key, "Declined kind #{kind.label}.")

        {:noreply,
         socket
         |> mark_own_write()
         |> put_flash(:info, "Declined #{kind.label}.")
         |> load_tab()}
    end
  end

  def handle_event("approve-link-kind", %{"key" => key}, socket) do
    case Ontology.approve_link_kind(:owner, key) do
      {:ok, link_kind} ->
        change_id = last_schema_change("link_kinds", link_kind.id)

        {:noreply,
         socket
         |> mark_own_write()
         |> toast("Approved link kind #{link_kind.label}.", change_id, :change)
         |> load_reference()
         |> load_tab()}

      error ->
        {:noreply, refused(socket, error)}
    end
  end

  def handle_event("reject-link-kind", %{"key" => key}, socket) do
    case Repo.get_by(LinkKind, key: key, status: :proposed) do
      nil ->
        {:noreply, put_flash(socket, :error, "That link kind proposal is no longer waiting.")}

      link_kind ->
        settle_proposals("link_kind_key", key, "Declined link kind #{link_kind.label}.")

        {:noreply,
         socket
         |> mark_own_write()
         |> put_flash(:info, "Declined #{link_kind.label}.")
         |> load_tab()}
    end
  end

  ## Toast undo / dismiss

  def handle_event("undo-fact", %{"change" => change_id}, socket) do
    case Ontology.undo(:owner, change_id) do
      {:ok, _change} ->
        back = undo_back_ref(socket.assigns, change_id)

        socket =
          socket
          |> mark_own_write()
          |> assign(fact_toast: nil)
          |> put_flash(:info, "Undone.")

        if back do
          {:noreply, patch_after_write(socket, %{"fact" => back})}
        else
          {:noreply, reload_all(socket)}
        end

      error ->
        {:noreply, socket |> assign(fact_toast: nil) |> refused(error)}
    end
  end

  def handle_event("undo-authored-fact", %{"fact_id" => fact_id}, socket) do
    case Ontology.retract(:owner, fact_id) do
      {:ok, _fact} ->
        {:noreply,
         socket
         |> mark_own_write()
         |> assign(fact_toast: nil)
         |> put_flash(:info, "Undone.")
         |> reload_all()}

      error ->
        {:noreply, socket |> assign(fact_toast: nil) |> refused(error)}
    end
  end

  def handle_event("undo-merge", %{"change" => change_id}, socket) do
    socket = socket |> mark_own_write() |> assign(fact_toast: nil)

    case Ontology.unmerge(:owner, change_id) do
      {:ok, _merge} -> {:noreply, socket |> put_flash(:info, "Taken back.") |> reload_all()}
      {:error, _changed} -> {:noreply, put_flash(socket, :error, MergeSheet.too_late())}
    end
  end

  def handle_event("dismiss-fact-toast", _params, socket),
    do: {:noreply, assign(socket, fact_toast: nil)}

  ## Handle info / async

  @impl Phoenix.LiveView
  def handle_info({:fact_author, :close}, socket) do
    {:noreply, assign(socket, author_sheet: nil)}
  end

  def handle_info({:fact_author, {:saved, payload}}, socket) do
    text =
      case payload.mode do
        :decision -> "Added decision."
        _ -> "Added fact."
      end

    fact_ref =
      if socket.assigns.tab in ["facts", "decisions"] and payload[:fact],
        do: payload.fact.ref,
        else: socket.assigns.fact_ref

    socket =
      socket
      |> mark_own_write()
      |> assign(author_sheet: nil, fact_ref: fact_ref)
      |> put_private(:memory_view, %{socket.private.memory_view | panel_key: fact_ref})
      |> author_toast(text, payload)
      |> reload_all()

    {:noreply, socket}
  end

  def handle_info({:merge_sheet, :close}, socket),
    do: {:noreply, push_patch(socket, to: memory_href(socket.assigns, %{}))}

  def handle_info({:merge_sheet, {:merged, merge}}, socket) do
    {:noreply,
     socket
     |> mark_own_write()
     |> toast("Merged #{merge.loser.name} into #{merge.survivor.name}.", merge.change_id, :merge)
     |> patch_after_write(%{"subject" => merge.survivor.id, "fact" => nil})}
  end

  def handle_info({:merge_sheet, :taken_back}, socket) do
    {:noreply,
     socket |> mark_own_write() |> put_flash(:info, "Taken back.") |> patch_after_write(%{})}
  end

  def handle_info({:fact_toast_expired, id}, socket) do
    case socket.assigns[:fact_toast] do
      %{id: ^id} -> {:noreply, assign(socket, fact_toast: nil)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:domain_focus_changed, focus}, socket) do
    domain = focus_domain(focus)

    {:noreply,
     push_patch(socket, to: memory_href(socket.assigns, %{"domain" => domain, "fact" => nil}))}
  end

  def handle_info({:ledger_changed, notice}, socket) do
    tables = Map.get(notice, :tables, [])
    relevant? = tables == [] or Enum.any?(tables, &(&1 in @relevant_tables))

    cond do
      not connected?(socket) or not relevant? ->
        {:noreply, socket}

      socket.private[:skip_ledger_broadcast] ->
        {:noreply, put_private(socket, :skip_ledger_broadcast, false)}

      true ->
        {:noreply, coalesce_ledger_refresh(socket)}
    end
  end

  def handle_info({:memory_ledger_cooldown, token}, socket) do
    case socket.private[:ledger_coalesce] do
      {^token, _timer, true} ->
        next = make_ref()
        timer = Process.send_after(self(), {:memory_ledger_cooldown, next}, @ledger_coalesce_ms)

        {:noreply,
         socket
         |> put_private(:ledger_coalesce, {next, timer, false})
         |> reload_all()}

      {^token, _timer, false} ->
        {:noreply, put_private(socket, :ledger_coalesce, nil)}

      _stale ->
        {:noreply, socket}
    end
  end

  def handle_info(:flush_memory_refresh, socket) do
    case socket.private[:ledger_coalesce] do
      {_token, timer, true} ->
        Process.cancel_timer(timer)
        {:noreply, socket |> put_private(:ledger_coalesce, nil) |> reload_all()}

      {_token, timer, false} ->
        Process.cancel_timer(timer)
        {:noreply, put_private(socket, :ledger_coalesce, nil)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async(:load_memory, {:ok, {tab_key, ref_data, payload}}, socket) do
    state = socket.private.memory_view

    if state.tab_key == tab_key do
      socket =
        socket
        |> put_private(:memory_pin_refs, %{})
        |> then(fn s ->
          if ref_data do
            s
            |> apply_reference(ref_data)
            |> put_private(:memory_view, %{state | ref_loaded?: true})
          else
            s
          end
        end)
        |> apply_memory_payload(payload)
        |> then(fn s ->
          if ref_data != nil and not is_nil(s.assigns.fact_ref) and is_nil(s.assigns.panel),
            do: load_panel(s),
            else: s
        end)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:load_memory, {:exit, :shutdown}, socket), do: {:noreply, socket}
  def handle_async(:load_memory, {:exit, {:shutdown, _reason}}, socket), do: {:noreply, socket}

  def handle_async(:load_memory, {:exit, reason}, socket) do
    Logger.warning("Could not load /memory tab #{socket.assigns.tab}: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(loading?: false, failed?: true)
     |> put_flash(:error, "Could not load memory. Try reloading.")}
  end

  def handle_async({:fact_history, ref, _token}, {:ok, {ref, entries}}, socket) do
    case socket.assigns.panel do
      %{fact: %{ref: ^ref}} = panel ->
        {:noreply, assign(socket, panel: %{panel | history: entries})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_async({:fact_history, ref, _token}, {:exit, _reason}, socket) do
    case socket.assigns.panel do
      %{fact: %{ref: ^ref} = fact} = panel ->
        failure = %{
          what: "Load fact history",
          error: "History query failed.",
          records: [fact.ref],
          modules: ["OnticWeb.ProjectLive.Facts"]
        }

        {:noreply, assign(socket, panel: %{panel | history: failure})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_async({:fact_history, _ref, _token}, _result, socket), do: {:noreply, socket}

  ## Data loading

  defp mark_own_write(socket) do
    socket =
      case socket.private[:ledger_coalesce] do
        {_token, timer, _dirty?} ->
          Process.cancel_timer(timer)
          put_private(socket, :ledger_coalesce, nil)

        nil ->
          socket
      end

    put_private(socket, :skip_ledger_broadcast, true)
  end

  defp patch_after_write(socket, changes) do
    state = socket.private.memory_view

    socket
    |> put_private(:memory_view, %{state | dirty?: true})
    |> push_patch(to: memory_href(socket.assigns, changes))
  end

  defp coalesce_ledger_refresh(socket) do
    case socket.private[:ledger_coalesce] do
      {token, timer, _dirty?} ->
        put_private(socket, :ledger_coalesce, {token, timer, true})

      nil ->
        token = make_ref()
        timer = Process.send_after(self(), {:memory_ledger_cooldown, token}, @ledger_coalesce_ms)

        socket
        |> put_private(:ledger_coalesce, {token, timer, false})
        |> reload_all()
    end
  end

  defp reload_all(socket) do
    socket
    |> put_private(:memory_pin_refs, %{})
    |> assign(loading?: false)
    |> load_reference()
    |> load_tab()
    |> load_panel()
  end

  defp start_memory_async(socket, tab_key, load_ref?) do
    ctx = memory_load_ctx(socket)

    start_async(socket, :load_memory, fn ->
      {ref_data, ctx} =
        if load_ref? do
          ref = fetch_reference_data()
          {ref, Map.merge(ctx, ref)}
        else
          {nil, ctx}
        end

      {tab_key, ref_data, fetch_tab_payload(ctx)}
    end)
  end

  defp memory_load_ctx(socket) do
    a = socket.assigns

    %{
      tab: a.tab,
      q: a.q,
      domain: a.domain,
      project_filter: a.project_filter,
      kind_filter: a.kind_filter,
      review_filter: a.review_filter,
      subject_filter: a.subject_filter,
      fact_ref: a.fact_ref,
      domain_focus: a[:domain_focus],
      projects: a.projects,
      projects_by_id: a.projects_by_id,
      glyphs: a.glyphs,
      labels: a.labels
    }
  end

  defp fetch_reference_data do
    {projects, kinds, link_kinds, glyphs, labels} =
      Repo.read_many([
        fn -> Projects.list(as: :owner) end,
        &Ontology.kinds/0,
        &Ontology.link_kinds/0,
        &Facts.glyphs/0,
        &Facts.labels/0
      ])

    %{
      projects: projects,
      projects_by_id: Map.new(projects, &{&1.id, &1}),
      approved_kinds: Enum.filter(kinds, &(&1.status == :approved)),
      approved_link_kinds: Enum.filter(link_kinds, &(&1.status == :approved)),
      glyphs: glyphs,
      labels: labels
    }
  end

  defp apply_reference(socket, ref) do
    assign(socket,
      projects: ref.projects,
      projects_by_id: ref.projects_by_id,
      approved_kinds: ref.approved_kinds,
      approved_link_kinds: ref.approved_link_kinds,
      glyphs: ref.glyphs,
      labels: ref.labels
    )
  end

  defp load_reference(socket) do
    ref = fetch_reference_data()
    state = socket.private.memory_view

    socket
    |> apply_reference(ref)
    |> put_private(:memory_view, %{state | ref_loaded?: true})
  end

  defp load_tab(socket) do
    ctx = memory_load_ctx(socket)
    apply_memory_payload(socket, fetch_tab_payload(ctx))
  end

  defp fetch_tab_payload(%{tab: tab} = ctx) when tab in ["facts", "decisions"] do
    {tab_counts, page, subject_label} =
      Repo.read_many([
        fn -> Ontology.memory_tab_counts() end,
        fn -> fetch_facts_page(ctx, nil) end,
        fn ->
          if ctx.subject_filter do
            case Repo.get(Node, ctx.subject_filter) do
              %Node{name: name} -> name
              nil -> nil
            end
          end
        end
      ])

    total =
      if tab == "facts" and ctx.q == "" and ctx.kind_filter == "" and ctx.review_filter == "" and
           is_nil(ctx.subject_filter) do
        Ontology.memory_tab_counts(domain: ctx.domain, project_id: ctx.project_filter).facts
      else
        count_filtered_facts(ctx)
      end

    has_any? = if tab == "decisions", do: tab_counts.decisions > 0, else: tab_counts.facts > 0

    {:facts,
     %{
       rows: page.rows,
       cursor: page.cursor,
       more?: page.more?,
       total: max(total, length(page.rows)),
       tab_counts: tab_counts,
       has_source?: has_any? or filtered?(ctx),
       subject_label: subject_label
     }}
  end

  defp fetch_tab_payload(%{tab: "people"} = ctx) do
    {tab_counts, page} =
      Repo.read_many([
        fn -> Ontology.memory_tab_counts() end,
        fn -> fetch_people_page(ctx, nil) end
      ])

    total =
      if ctx.q == "" do
        Ontology.people_counts(domain: ctx.domain, project_id: ctx.project_filter).total
      else
        length(page.people)
      end

    {:people,
     %{
       people: page.people,
       cursor: page.cursor,
       more?: page.more?,
       total: max(total, length(page.people)),
       tab_counts: tab_counts,
       has_source?: tab_counts.people > 0 or filtered?(ctx)
     }}
  end

  defp fetch_tab_payload(%{tab: "schema"}) do
    {kinds, link_kinds, open_proposals, node_counts, fact_counts} =
      Repo.read_many([
        &Ontology.kinds/0,
        &Ontology.link_kinds/0,
        fn ->
          Repo.all(
            from i in Pending.Item,
              where: i.kind == :proposal and i.status == :open
          )
        end,
        fn ->
          Repo.all(
            from n in Node,
              where: is_nil(n.retired_at),
              group_by: n.kind_key,
              select: {n.kind_key, count(n.id)}
          )
          |> Map.new()
        end,
        fn ->
          Repo.all(
            from f in Fact,
              where: is_nil(f.retired_at) and f.status != :replaced,
              group_by: f.predicate,
              select: {f.predicate, count(f.id)}
          )
          |> Map.new()
        end
      ])

    open_kind_keys =
      for %Pending.Item{refs: %{"kind_key" => key}} <- open_proposals, into: MapSet.new(), do: key

    open_link_keys =
      for %Pending.Item{refs: %{"link_kind_key" => key}} <- open_proposals,
          into: MapSet.new(),
          do: key

    {approved_kinds, raw_proposed_kinds} = Enum.split_with(kinds, &(&1.status == :approved))

    {proposed_kinds, declined_kinds} =
      Enum.split_with(raw_proposed_kinds, &MapSet.member?(open_kind_keys, &1.key))

    {approved_links, raw_proposed_links} = Enum.split_with(link_kinds, &(&1.status == :approved))

    {proposed_links, declined_links} =
      Enum.split_with(raw_proposed_links, &MapSet.member?(open_link_keys, &1.key))

    {:schema,
     %{
       schema: %{
         approved_kinds: approved_kinds,
         proposed_kinds: proposed_kinds,
         declined_kinds: declined_kinds,
         approved_links: approved_links,
         proposed_links: proposed_links,
         declined_links: declined_links,
         node_counts: node_counts,
         fact_counts: fact_counts
       }
     }}
  end

  # Facts that were put away are read only when the filter asks for them.
  defp listed_facts("put_away"),
    do: where(facts_and_nodes(), [fact: f], f.end_reason == :put_away)

  defp listed_facts(_review), do: standing_facts()

  defp standing_facts,
    do: where(facts_and_nodes(), [fact: f], is_nil(f.retired_at) and f.status != :replaced)

  defp facts_and_nodes do
    from(f in Fact,
      as: :fact,
      join: s in Node,
      as: :subject,
      on: s.id == f.subject_id,
      left_join: o in Node,
      as: :object,
      on: o.id == f.object_node_id,
      left_join: p in Ontic.Projects.Project,
      as: :project,
      on: p.id == f.project_id,
      where: is_nil(s.retired_at)
    )
  end

  defp filtered_facts_query(ctx) do
    in_scope =
      listed_facts(ctx.review_filter)
      |> filter_domain(ctx.domain)
      |> filter_project(ctx.project_filter)

    in_scope
    |> then(fn query ->
      if ctx.tab == "decisions",
        do:
          query
          |> where([subject: s], s.kind_key == "decision")
          |> Resolver.without_record(in_scope),
        else: query
    end)
    |> filter_kind(ctx.tab, ctx.kind_filter)
    |> filter_review(ctx.review_filter)
    |> filter_subject(ctx.subject_filter)
    |> filter_search(ctx.q)
  end

  defp count_filtered_facts(ctx) do
    ctx
    |> filtered_facts_query()
    |> Repo.aggregate(:count)
  end

  defp fetch_facts_page(ctx, cursor) do
    %{
      tab: tab,
      projects_by_id: projects_by_id,
      glyphs: glyphs,
      labels: labels
    } = ctx

    fetched =
      ctx
      |> filtered_facts_query()
      |> apply_facts_cursor(cursor)
      |> order_by([fact: f], desc: f.inserted_at, asc: f.ref)
      |> limit(^(@page_size + 1))
      |> preload([subject: s, object: o], subject: s, object_node: o)
      |> Repo.all()

    more? = length(fetched) > @page_size
    page_facts = Enum.take(fetched, @page_size)
    page_ids = Enum.map(page_facts, & &1.id)

    standing_ids =
      for f <- page_facts, is_nil(f.retired_at) and f.status != :replaced, do: f.id

    {gone_set, review_set} =
      Repo.read_many([
        fn -> Ontology.missing_origins_for(page_ids, true) end,
        fn -> Ontology.needs_review_for(standing_ids) end
      ])

    facts =
      page_facts
      |> Enum.map(fn fact ->
        %{
          fact
          | source_gone: MapSet.member?(gone_set, fact.id),
            needs_review: MapSet.member?(review_set, fact.id)
        }
      end)
      |> Facts.name_conversations()

    changers = Facts.changers(facts)

    replacing =
      if tab == "decisions",
        do: facts |> Enum.map(& &1.subject_id) |> Enum.uniq() |> Resolver.replacing(:personal),
        else: %{}

    rows =
      for fact <- facts do
        project = fact.project_id && projects_by_id[fact.project_id]

        statement =
          if tab == "decisions",
            do: Facts.decision_statement(fact, labels),
            else: Facts.statement(fact, labels)

        scope_label = if project, do: project.name, else: "Global"
        by = for {name, _ref} <- Map.get(replacing, fact.subject_id, []), do: name
        mark = Facts.superseded_mark(by) || Stamp.stamp(fact.inserted_at)

        %{
          fact:
            fact
            |> Map.take([
              :id,
              :ref,
              :status,
              :review,
              :agent_changed,
              :source_gone,
              :retired_at,
              :needs_review
            ])
            |> Map.put(:project_slug, project && project.slug),
          statement: statement,
          glyph: Map.get(glyphs, fact.subject.kind_key, :note),
          sub: "#{scope_label} · #{mark}",
          changed_by: changers[fact.id],
          open: ctx.fact_ref == fact.ref,
          href: memory_href(ctx, %{"fact" => fact.ref})
        }
      end

    next_cursor =
      case List.last(facts) do
        nil -> nil
        last -> {last.inserted_at, last.ref}
      end

    %{rows: rows, cursor: next_cursor, more?: more?}
  end

  defp apply_facts_cursor(query, nil), do: query

  defp apply_facts_cursor(query, {inserted_at, ref}) do
    where(
      query,
      [fact: f],
      f.inserted_at < ^inserted_at or (f.inserted_at == ^inserted_at and f.ref > ^ref)
    )
  end

  defp fetch_people_page(ctx, cursor) do
    %{q: q, domain: domain, project_filter: project_filter, projects_by_id: projects_by_id} = ctx

    fetched =
      from(n in Node,
        as: :node,
        left_join: p in Ontic.Projects.Project,
        as: :project,
        on: p.id == n.project_id,
        where: n.kind_key == "person" and is_nil(n.retired_at)
      )
      |> filter_node_domain(domain)
      |> filter_node_project(project_filter)
      |> filter_node_search(q)
      |> apply_people_cursor(cursor)
      |> order_by([node: n], asc: n.name, asc: n.inserted_at)
      |> limit(^(@page_size + 1))
      |> Repo.all()

    more? = length(fetched) > @page_size
    nodes = Enum.take(fetched, @page_size)
    node_ids = Enum.map(nodes, & &1.id)

    {accounts, fact_counts} =
      if node_ids == [] do
        {%{}, %{}}
      else
        {accounts, sub_counts, obj_counts} =
          Repo.read_many([
            fn -> People.accounts_by_node(node_ids) end,
            fn ->
              from(f in Fact,
                where:
                  is_nil(f.retired_at) and f.status != :replaced and f.subject_id in ^node_ids,
                group_by: f.subject_id,
                select: {f.subject_id, count(f.id)}
              )
              |> Repo.all()
              |> Map.new()
            end,
            fn ->
              from(f in Fact,
                where:
                  is_nil(f.retired_at) and f.status != :replaced and
                    f.object_node_id in ^node_ids and f.object_node_id != f.subject_id,
                group_by: f.object_node_id,
                select: {f.object_node_id, count(f.id)}
              )
              |> Repo.all()
              |> Map.new()
            end
          ])

        {accounts, Map.merge(sub_counts, obj_counts, fn _k, a, b -> a + b end)}
      end

    people =
      for person <- nodes do
        project = person.project_id && projects_by_id[person.project_id]
        linked = Map.get(accounts, person.id, [])

        %{
          person: person,
          project: project,
          accounts:
            Enum.map(linked, fn a ->
              "#{People.system_name(a.system)} #{a.external_id}"
            end),
          fact_count: Map.get(fact_counts, person.id, 0),
          href:
            memory_href(ctx, %{
              "tab" => "facts",
              "subject" => person.id,
              "fact" => nil
            })
        }
      end

    next_cursor =
      case List.last(nodes) do
        nil -> nil
        last -> {last.name, last.inserted_at}
      end

    %{people: people, cursor: next_cursor, more?: more?}
  end

  defp apply_people_cursor(query, nil), do: query

  defp apply_people_cursor(query, {name, inserted_at}) do
    where(
      query,
      [node: n],
      n.name > ^name or (n.name == ^name and n.inserted_at > ^inserted_at)
    )
  end

  defp apply_memory_payload(socket, {:facts, data}) do
    socket
    |> put_private(:row_index, Map.new(data.rows, &{&1.fact.ref, &1}))
    |> assign(
      loading?: false,
      failed?: false,
      rows_count: length(data.rows),
      rows_total: data.total,
      rows_cursor: data.cursor,
      rows_more?: data.more?,
      tab_counts: data.tab_counts,
      has_source?: data.has_source?,
      subject_label: data.subject_label
    )
    |> stream(:rows, data.rows, reset: true)
  end

  defp apply_memory_payload(socket, {:people, data}) do
    assign(socket,
      loading?: false,
      failed?: false,
      people: data.people,
      people_total: data.total,
      people_cursor: data.cursor,
      people_more?: data.more?,
      tab_counts: data.tab_counts,
      has_source?: data.has_source?
    )
  end

  defp apply_memory_payload(socket, {:schema, data}) do
    assign(socket, loading?: false, failed?: false, schema: data.schema)
  end

  defp select_rows(%{assigns: %{tab: tab, fact_ref: ref}} = socket, previous)
       when tab in ["facts", "decisions"] do
    index = socket.private.row_index

    {socket, updated_index} =
      [previous, ref]
      |> Enum.uniq()
      |> Enum.reduce({socket, index}, fn
        nil, acc ->
          acc

        key, {sock, idx} ->
          case Map.get(idx, key) do
            nil ->
              {sock, idx}

            row ->
              updated = %{row | open: key == ref}
              {stream_insert(sock, :rows, updated), Map.put(idx, key, updated)}
          end
      end)

    put_private(socket, :row_index, updated_index)
  end

  defp select_rows(socket, _previous), do: socket

  defp load_panel(socket) do
    socket
    |> assign(panel: nil)
    |> fetch_panel()
  end

  defp fetch_panel(%{assigns: %{fact_ref: nil}} = socket), do: socket

  defp fetch_panel(%{assigns: %{fact_ref: ref, glyphs: glyphs, labels: labels}} = socket) do
    case Facts.panel(ref, :personal) do
      {:ok, p} ->
        [told] = Facts.name_conversations([p.fact])
        project = p.fact.project_id && socket.assigns.projects_by_id[p.fact.project_id]
        {in_context?, socket} = socket_fact_in_session_context?(socket, project, p.fact)

        panel = %{
          fact: p.fact,
          in_session_context: in_context?,
          decision:
            if(p.fact.subject.kind_key == "decision" or p.fact.needs_review,
              do: %{
                record:
                  Facts.record_links(p.record, ref, &memory_href(socket.assigns, %{"fact" => &1})),
                applies: (project && project.name) || "Global",
                reason: Resolver.reason(p.fact),
                dependents:
                  if project do
                    for {dep_ref, name} <- Resolver.dependents(project, p.fact.id),
                        do: {name, memory_href(socket.assigns, %{"fact" => dep_ref})}
                  else
                    []
                  end
              }
            ),
          conflict: p.conflict,
          conflict_card:
            Attention.conflict(p.conflict, {p.fact, p.conflict_peer, labels}, :personal),
          changed_by: p.changed_by,
          statement:
            if(p.fact.subject.kind_key == "decision",
              do: Facts.decision_statement(told, labels),
              else: Facts.statement(told, labels)
            ),
          glyph: Map.get(glyphs, p.fact.subject.kind_key, :note),
          now: p.now && Facts.value(p.now),
          now_ref: p.now && p.now.ref,
          premises: Enum.map(p.changed_premises, &premise_entry(&1, socket.assigns)),
          sources:
            for %{source: s, excerpt: excerpt, gone: gone} <- p.sources do
              %{
                id: s.id,
                label: Facts.source_label(s),
                at: day(Facts.source_at(s)),
                excerpt: excerpt,
                gone: gone,
                href:
                  Files.href(s) || OnticWeb.SessionComponents.turn_href(s) ||
                    (project && OnticWeb.ArchiveLive.source_href(project, s)) || s.url
              }
            end,
          history: nil,
          links:
            p.neighbors
            |> Facts.name_conversations()
            |> Facts.other_links(ref)
            |> Enum.map(&link_entry(&1, socket.assigns)),
          map_center: %{
            label: p.fact.subject.name,
            glyph: Map.get(glyphs, p.fact.subject.kind_key, :note)
          },
          map_nodes:
            p.neighbors
            |> Facts.name_conversations()
            |> Enum.map(&link_entry(&1, socket.assigns))
        }

        socket
        |> assign(panel: panel)
        |> load_history()

      :error ->
        socket
        |> assign(panel: nil)
        |> put_flash(:error, "Ontic has no fact #{ref}. The link may be out of date.")
    end
  end

  defp socket_fact_in_session_context?(socket, project, fact) do
    domain =
      cond do
        project != nil -> project.domain
        fact.subject && fact.subject.domain in [:work, :personal] -> fact.subject.domain
        true -> :personal
      end

    key = {project && project.id, domain}
    cache = socket.private[:memory_pin_refs] || %{}

    case Map.get(cache, key) do
      %MapSet{} = refs ->
        {MapSet.member?(refs, fact.ref), socket}

      nil ->
        snapshot_facts = Context.Snapshot.build_facts(project, domain, DateTime.utc_now())
        refs = MapSet.new(snapshot_facts.pins, & &1.ref)

        {MapSet.member?(refs, fact.ref),
         put_private(socket, :memory_pin_refs, Map.put(cache, key, refs))}
    end
  end

  defp load_history(%{assigns: %{panel: %{fact: fact}}} = socket) do
    start_async(socket, {:fact_history, fact.ref, make_ref()}, fn ->
      {fact.ref, Enum.map(Facts.history(fact, :personal), &%{&1 | at: Stamp.stamp(&1.at)})}
    end)
  end

  defp load_history(socket), do: socket

  ## Query helpers

  defp filter_domain(query, "work") do
    where(
      query,
      [subject: s, project: p],
      (not is_nil(p.id) and p.domain == :work) or (is_nil(p.id) and s.domain == :work)
    )
  end

  defp filter_domain(query, "personal") do
    where(
      query,
      [subject: s, project: p],
      (not is_nil(p.id) and p.domain == :personal) or (is_nil(p.id) and s.domain == :personal)
    )
  end

  defp filter_domain(query, _other), do: query

  defp filter_project(query, "global"), do: where(query, [fact: f], is_nil(f.project_id))

  defp filter_project(query, id) when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> where(query, [fact: f], f.project_id == ^uuid)
      :error -> query
    end
  end

  defp filter_project(query, _other), do: query

  defp filter_kind(query, "facts", kind) when is_binary(kind) and kind != "",
    do: where(query, [subject: s], s.kind_key == ^kind)

  defp filter_kind(query, _tab, _kind), do: query

  defp filter_review(query, "confirmed"),
    do: where(query, [fact: f], f.review in [:confirmed, :corrected] and f.status != :conflict)

  defp filter_review(query, "needs_review"),
    do: where(query, [fact: f], f.review == :unreviewed or f.agent_changed == true)

  defp filter_review(query, "conflict"),
    do: where(query, [fact: f], f.status == :conflict)

  defp filter_review(query, _other), do: query

  defp filter_subject(query, nil), do: query

  defp filter_subject(query, id),
    do: where(query, [fact: f], f.subject_id == ^id or f.object_node_id == ^id)

  defp filter_search(query, q) when is_binary(q) do
    trimmed = String.trim(q)

    if trimmed == "" do
      query
    else
      pattern = "%" <> escape_like(trimmed) <> "%"

      where(
        query,
        [fact: f, subject: s, object: o],
        matches(s.name, ^pattern) or matches(o.name, ^pattern) or
          matches(coalesce(f.value_text, ""), ^pattern) or matches(f.predicate, ^pattern) or
          matches(f.ref, ^pattern)
      )
    end
  end

  defp filter_search(query, _q), do: query

  defp filter_node_domain(query, "work"),
    do:
      where(
        query,
        [node: n, project: p],
        p.domain == :work or (is_nil(p.id) and n.domain == :work)
      )

  defp filter_node_domain(query, "personal"),
    do:
      where(
        query,
        [node: n, project: p],
        p.domain == :personal or (is_nil(p.id) and n.domain == :personal)
      )

  defp filter_node_domain(query, _other), do: query

  defp filter_node_project(query, "global"), do: where(query, [node: n], is_nil(n.project_id))

  defp filter_node_project(query, id) when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> where(query, [node: n], n.project_id == ^uuid)
      :error -> query
    end
  end

  defp filter_node_project(query, _other), do: query

  defp filter_node_search(query, q) when is_binary(q) do
    trimmed = String.trim(q)

    if trimmed == "" do
      query
    else
      pattern = "%" <> escape_like(trimmed) <> "%"
      where(query, [node: n], matches(n.name, ^pattern))
    end
  end

  defp filter_node_search(query, _q), do: query

  defp escape_like(text),
    do:
      text
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")

  ## Helpers

  defp fetch_fact(ref) do
    case Ontology.get(ref, as: :owner) do
      {:ok, %Fact{} = fact} -> {:ok, fact}
      _ -> {:error, :unknown_fact}
    end
  end

  defp change_value(%{predicate: "agreement"} = fact, %{value: value}),
    do: Ontology.revise_agreement(:owner, fact, value)

  defp change_value(fact, new), do: Ontology.correct(:owner, fact.id, new)

  defp retire_value(%{predicate: "agreement"} = fact),
    do: Ontology.revise_agreement(:owner, fact, :retire)

  defp retire_value(fact), do: Ontology.retract(:owner, fact.id)

  defp corrected_attrs(%{object_node_id: nil}, value), do: {:ok, %{value: value}}

  defp corrected_attrs(%{object_node: old}, name) do
    with {:ok, node} <-
           Ontology.create_node(:owner, %{
             kind: old.kind_key,
             name: name,
             domain: old.domain,
             project_id: old.project_id
           }),
         do: {:ok, %{object_id: node.id}}
  end

  defp settle_proposals(ref_key, key, receipt) do
    for item <- Pending.open_for(:proposal, ref_key, key) do
      Pending.settle(:owner, item.id, receipt)
    end
  end

  defp last_schema_change(table, row_id) do
    Repo.one(
      from r in "change_rows",
        where: r.table_name == ^table and r.row_id == ^row_id,
        order_by: [desc: r.at],
        limit: 1,
        select: type(r.change_id, Ecto.UUID)
    )
  end

  defp author_toast(socket, text, %{undo_mode: :change, change_id: change_id})
       when is_binary(change_id),
       do: toast(socket, text, change_id, :change)

  defp author_toast(socket, text, %{undo_mode: :retract, fact: %Fact{id: fact_id}}),
    do: toast(socket, text, fact_id, :retract)

  defp author_toast(socket, text, _payload), do: put_flash(socket, :info, text)

  defp toast(socket, text, target_id, undo_mode, back \\ nil) do
    id = System.unique_integer([:positive])
    Process.send_after(self(), {:fact_toast_expired, id}, @toast_ms)

    assign(socket,
      fact_toast: %{
        id: id,
        text: text,
        target_id: target_id,
        undo_mode: undo_mode,
        back: back
      }
    )
  end

  defp undo_back_ref(
         %{fact_toast: %{target_id: id, back: {shown, before}}, fact_ref: shown},
         id
       ),
       do: before

  defp undo_back_ref(_assigns, _id), do: nil

  defp refused(socket, {:error, :changed_since}),
    do: put_flash(socket, :error, "Undo did nothing because the item changed after that.")

  defp refused(socket, {:error, :nothing_to_override}),
    do: put_flash(socket, :error, "There is no earlier value to put back.")

  defp refused(socket, {:error, :resolved}),
    do: put_flash(socket, :error, "That conflict is already resolved.")

  defp refused(socket, _other), do: put_flash(socket, :error, "That did not work. Try again.")

  defp premise_entry(premise, %{glyphs: glyphs, labels: labels} = assigns) do
    %{
      ref: premise.ref,
      label: Facts.statement(premise, labels),
      glyph: Map.get(glyphs, premise.subject.kind_key, :note),
      change: FactComponents.premise_change(premise),
      href: memory_href(assigns, %{"fact" => premise.ref})
    }
  end

  defp link_entry(%{fold: kind, count: n}, %{glyphs: glyphs}) do
    %{
      label: "#{n} #{kind_words(kind, n)}, not listed",
      glyph: Map.get(glyphs, to_string(kind), :note),
      predicate: nil,
      fold: kind_words(kind, 2),
      count: n
    }
  end

  defp link_entry(%{node: node, predicate: predicate, ref: ref}, assigns) do
    %{
      label: node.name,
      glyph: Map.get(assigns.glyphs, node.kind_key, :note),
      predicate: Map.get(assigns.labels, predicate, predicate),
      href: memory_href(assigns, %{"fact" => ref})
    }
  end

  defp kind_words(:other, 1), do: "other link"
  defp kind_words(:other, _n), do: "other links"

  defp kind_words(kind, n) do
    words = kind |> to_string() |> String.replace("_", " ")

    cond do
      n == 1 -> words
      words == "person" -> "people"
      true -> words <> "s"
    end
  end

  defp memory_href(assigns, changes) do
    query =
      %{
        "tab" => if(assigns.tab != "facts", do: assigns.tab),
        "q" => blank_nil(assigns.q),
        "domain" => assigns.domain,
        "project" => blank_nil(assigns.project_filter),
        "kind" => blank_nil(assigns.kind_filter),
        "review" => blank_nil(assigns.review_filter),
        "subject" => assigns.subject_filter,
        "fact" => assigns.fact_ref
      }
      |> Map.merge(changes)
      |> Enum.reject(fn
        {"domain", ""} -> false
        {_k, nil} -> true
        {_k, ""} -> true
        _ -> false
      end)
      |> Enum.reject(fn
        {"domain", ""} ->
          focus_domain(assigns[:domain_focus]) == ""

        _ ->
          false
      end)
      |> Enum.sort()

    if query == [], do: "/memory", else: "/memory?" <> URI.encode_query(query)
  end

  defp filtered?(assigns) do
    assigns.q != "" or assigns.domain != "" or assigns.project_filter != "" or
      assigns.kind_filter != "" or assigns.review_filter != "" or assigns.subject_filter != nil
  end

  # How many rows of the tab a filter that matches none of them hides.
  defp hidden(assigns) do
    if filtered?(assigns), do: assigns.tab_counts[String.to_existing_atom(assigns.tab)], else: 0
  end

  defp hidden_words(1, one, _many), do: "1 #{one} is hidden."
  defp hidden_words(n, _one, many), do: "#{n} #{many} are hidden."

  defp focus_domain({:space, _slug} = focus), do: focus_domain(OnticWeb.DomainFocus.wall(focus))
  defp focus_domain(:work), do: "work"
  defp focus_domain(:personal), do: "personal"
  defp focus_domain(_all), do: ""

  defp parse_uuid(nil), do: nil
  defp parse_uuid(""), do: nil

  defp parse_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp blank_nil(nil), do: nil

  defp blank_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp filter_form(params), do: to_form(params, as: :filters)

  defp empty_schema do
    %{
      approved_kinds: [],
      proposed_kinds: [],
      declined_kinds: [],
      approved_links: [],
      proposed_links: [],
      declined_links: [],
      node_counts: %{},
      fact_counts: %{}
    }
  end

  defp search_placeholder("decisions"), do: "Search decisions"
  defp search_placeholder("people"), do: "Search people"
  defp search_placeholder(_), do: "Search facts"

  defp family_label(family),
    do: family |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp link_summary(%LinkKind{object: object, cardinality: cardinality}) do
    target = if object == :node, do: "links items", else: "plain value"
    card = if cardinality == :one, do: "single value", else: "multiple values"
    "#{target}, #{card}"
  end

  defp merge_item(id) do
    %{
      label: "Merge with another",
      icon: "hero-arrows-pointing-in-mini",
      patch: "/memory?" <> URI.encode_query(%{"subject" => id, "merge" => "1"})
    }
  end

  defp build_row_ctx(params, label, items) do
    %{
      id: params["row"],
      label: label,
      x: parse_point(params["x"]),
      y: parse_point(params["y"]),
      items: items
    }
  end

  defp parse_point(n) when is_integer(n), do: n
  defp parse_point(n) when is_float(n), do: round(n)
  defp parse_point(_), do: 0

  ## Render

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <:overlays>
        <.live_component
          :if={@author_sheet}
          module={FactAuthorSheet}
          id="fact-author-sheet"
          mode={@author_sheet.mode}
          project_id={@author_sheet.project_id}
          reset_token={@author_sheet.reset_token}
          default_domain={if(@domain == "personal", do: :personal, else: :work)}
          projects={@projects}
          kinds={@approved_kinds}
          link_kinds={@approved_link_kinds}
        />
        <.live_component
          :if={@merging? && @loaded?}
          module={MergeSheet}
          id="merge-sheet-view"
          node_id={@subject_filter}
        />
      </:overlays>

      <.page id="memory-page" width={:work}>
        <.page_head crumbs={@crumbs} title="Memory">
          <:actions>
            <.button
              id="memory-add-decision"
              intent={:tertiary}
              phx-click="open-author"
              phx-value-mode="decision"
            >
              <.icon name="hero-plus-mini" class="size-4" /> Add decision
            </.button>
            <.button
              id="memory-add-fact"
              intent={:primary}
              phx-click="open-author"
              phx-value-mode="fact"
            >
              <.icon name="hero-plus-mini" class="size-4" /> Add fact
            </.button>
          </:actions>
        </.page_head>

        <.not_listed
          id="memory-not-listed"
          what="Facts, decisions and people kept only"
          machines={linked_machines()}
          class="mb-3"
        />

        <div class="mb-4 flex flex-wrap items-center gap-3">
          <.segmented
            id="memory-tabs"
            label="Memory views"
            value={@tab}
            name="tab"
            on_pick="switch-tab"
            wrap
            options={[
              %{value: "facts", label: "Facts"},
              %{value: "decisions", label: "Decisions"},
              %{value: "people", label: "People"},
              %{value: "schema", label: "Schema"}
            ]}
          />
          <span
            :if={@subject_label && @tab in ["facts", "decisions"]}
            id="memory-subject-chip"
            class="inline-flex items-center gap-1.5 rounded-md bg-well px-2.5 py-1 text-meta font-semibold text-ink"
          >
            About {@subject_label}
            <.icon_button
              id="memory-clear-subject"
              icon="hero-x-mark-micro"
              label="Clear subject filter"
              size="xs"
              phx-click="clear-subject"
            />
          </span>
          <.button
            :if={@subject_label && @tab in ["facts", "decisions"]}
            id="memory-merge"
            intent={:tertiary}
            size="sm"
            patch={memory_href(assigns, %{"merge" => "1"})}
          >
            <.icon name="hero-arrows-pointing-in-mini" class="size-4" /> Merge with another
          </.button>
        </div>

        <div
          id="memory-toolbar"
          class="mb-4 flex min-h-(--o-control-sm) items-center max-desk:min-h-(--o-hit)"
        >
          <%= cond do %>
            <% @loaded? and @tab in ["facts", "decisions", "people"] -> %>
              <.filter_bar
                id="memory-filters"
                form={@filter_form}
                source={@has_source?}
                search={search_placeholder(@tab)}
                clear="clear-filters"
                class="mb-0 w-full"
                phx-change="filter"
                phx-submit="filter"
              >
                <:filter
                  field={:domain}
                  label="Domain"
                  options={[{"All domains", ""}, {"Work", "work"}, {"Personal", "personal"}]}
                />
                <:filter
                  field={:project}
                  label="Project"
                  options={
                    [{"All projects", ""}, {"Global", "global"}] ++
                      Enum.map(@projects, &{&1.name, &1.id})
                  }
                />
                <:filter
                  :if={@tab == "facts"}
                  field={:kind}
                  label="Kind"
                  options={[{"All kinds", ""}] ++ Enum.map(@approved_kinds, &{&1.label, &1.key})}
                />
                <:filter
                  :if={@tab in ["facts", "decisions"]}
                  field={:review}
                  label="Review"
                  options={[
                    {"All", ""},
                    {"Confirmed", "confirmed"},
                    {"Needs review", "needs_review"},
                    {"Conflicts", "conflict"},
                    {"Put away", "put_away"}
                  ]}
                />
              </.filter_bar>
            <% @loaded? and @tab == "schema" -> %>
              <div
                id="memory-schema-toolbar"
                class="flex flex-wrap items-center gap-2 text-meta text-graphite"
              >
                <%= if @loading? do %>
                  <span>Loading schema</span>
                <% else %>
                  <span>
                    {length(@schema.approved_kinds)} approved kinds · {length(@schema.approved_links)} approved link kinds
                  </span>
                  <.badge
                    :if={length(@schema.proposed_kinds) + length(@schema.proposed_links) > 0}
                    id="memory-schema-pending"
                    tone={:turn}
                  >
                    {length(@schema.proposed_kinds) + length(@schema.proposed_links)} waiting
                  </.badge>
                <% end %>
              </div>
            <% true -> %>
              <span aria-hidden="true" class="sr-only">Memory toolbar</span>
          <% end %>
        </div>

        <%= if @loaded? do %>
          <div class="panel:flex panel:items-start panel:gap-6">
            <div class="min-w-0 flex-1">
              <%= cond do %>
                <% @loading? -> %>
                  <div
                    id="memory-loading"
                    class="flex items-center gap-2 py-8 text-body-sm text-graphite"
                  >
                    <.spinner size="sm" /> Loading
                  </div>
                <% @failed? -> %>
                  <.empty_state id="memory-failed" icon="hero-exclamation-triangle">
                    Could not load memory.
                  </.empty_state>
                <% @tab in ["facts", "decisions"] -> %>
                  <.facts_list
                    tab={@tab}
                    rows={@streams.rows}
                    rows_count={@rows_count}
                    more?={@rows_more?}
                    hidden={hidden(assigns)}
                  />
                <% @tab == "people" -> %>
                  <.people_list
                    people={@people}
                    more?={@people_more?}
                    hidden={hidden(assigns)}
                  />
                <% @tab == "schema" -> %>
                  <.schema_view schema={@schema} glyphs={@glyphs} />
              <% end %>
            </div>

            <.context_menu
              :if={@ctx}
              id="memory-ctx-menu"
              label={@ctx.label}
              x={@ctx.x}
              y={@ctx.y}
              close="ctx_close"
              opener={@ctx.id}
            >
              <:item
                :for={item <- @ctx.items}
                icon={item[:icon]}
                patch={item[:patch]}
                navigate={item[:navigate]}
                copy={item[:copy]}
              >
                {item.label}
              </:item>
            </.context_menu>

            <.fact_panel
              :if={@panel}
              panel={@panel}
              close={memory_href(assigns, %{"fact" => nil})}
              correcting={@correcting}
              combining={@combining}
            />
          </div>
        <% end %>
      </.page>

      <:toast>
        <.toast
          :if={@fact_toast}
          id="memory-fact-toast"
          undo={
            if @fact_toast.target_id do
              case @fact_toast.undo_mode do
                :retract -> "undo-authored-fact"
                :merge -> "undo-merge"
                :change -> "undo-fact"
              end
            end
          }
          undo_value={
            if(@fact_toast.undo_mode == :retract,
              do: %{fact_id: @fact_toast.target_id},
              else: %{change: @fact_toast.target_id}
            )
          }
          dismiss="dismiss-fact-toast"
        >
          {@fact_toast.text}
        </.toast>
      </:toast>
    </Layouts.app>
    """
  end

  attr :tab, :string, required: true
  attr :rows, :any, required: true
  attr :rows_count, :integer, required: true
  attr :more?, :boolean, required: true
  attr :hidden, :integer, required: true

  defp facts_list(assigns) do
    ~H"""
    <.empty_state
      :if={@rows_count == 0}
      id={"memory-#{@tab}-empty"}
      icon={if(@tab == "decisions", do: "hero-scale", else: "hero-book-open")}
    >
      <%= cond do %>
        <% @hidden > 0 -> %>
          Nothing matches these filters. {if @tab == "decisions",
            do: hidden_words(@hidden, "decision", "decisions"),
            else: hidden_words(@hidden, "fact", "facts")}
        <% @tab == "decisions" -> %>
          No decisions recorded yet. Add one to keep it in session context.
        <% true -> %>
          No facts recorded yet. Add a fact to carry it across sessions.
      <% end %>
      <:action :if={@hidden == 0}>
        <.button
          id="memory-empty-add"
          intent={:secondary}
          phx-click="open-author"
          phx-value-mode={if(@tab == "decisions", do: "decision", else: "fact")}
        >
          <.icon name="hero-plus-mini" class="size-4" />
          {if @tab == "decisions", do: "Add decision", else: "Add fact"}
        </.button>
      </:action>
    </.empty_state>

    <.row_menus
      :if={@rows_count > 0}
      id="memory-fact-menus"
      rows="[id^=fact-row-]"
      class="block rounded-xl border border-line bg-raised p-1.5 shadow-hairline"
    >
      <div id="memory-fact-rows" phx-update="stream" data-rows class="flex flex-col gap-0.5">
        <.fact_row
          :for={{_id, row} <- @rows}
          fact={row.fact}
          statement={row.statement}
          glyph={row.glyph}
          sub={row.sub}
          href={row.href}
          open={row.open}
          changed_by={row.changed_by}
        />
      </div>
    </.row_menus>

    <.button
      :if={@more?}
      id="memory-load-more"
      intent={:secondary}
      phx-click="load-more"
      class="mt-3"
    >
      Show more
    </.button>
    """
  end

  attr :people, :list, required: true
  attr :more?, :boolean, default: false
  attr :hidden, :integer, required: true

  defp people_list(assigns) do
    ~H"""
    <.empty_state :if={@people == []} id="memory-people-empty" icon="hero-users">
      {if @hidden > 0,
        do: "No people match these filters. " <> hidden_words(@hidden, "person", "people"),
        else: "No people recorded yet."}
    </.empty_state>

    <.row_menus
      :if={@people != []}
      id="memory-people-menus"
      rows="[id^=person-row-]"
      class="flex flex-col divide-y divide-line overflow-hidden rounded-xl border border-line bg-raised shadow-hairline"
    >
      <.link
        :for={entry <- @people}
        id={"person-row-" <> entry.person.id}
        patch={entry.href}
        class="flex min-h-(--o-row-lg) items-center gap-3 px-4 py-2.5 transition-colors duration-(--o-dur-fast) hover:bg-hover"
      >
        <.who actor={%{kind: :person, name: entry.person.name}} />
        <span class="min-w-0 flex-1">
          <span class="block truncate text-body-sm font-semibold text-ink">{entry.person.name}</span>
          <span class="block truncate text-meta text-graphite">
            {if entry.project, do: entry.project.name, else: "Global"}
            <span :if={entry.accounts != []}>
              {" · " <> Enum.join(entry.accounts, ", ")}
            </span>
          </span>
        </span>
        <.domain_tag domain={entry.person.domain} class="shrink-0 max-desk:hidden" />
        <.badge :if={entry.fact_count > 0} tone={:quiet}>{entry.fact_count}</.badge>
        <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
      </.link>
    </.row_menus>

    <.button
      :if={@more?}
      id="memory-people-more"
      intent={:secondary}
      phx-click="load-more"
      class="mt-3"
    >
      Show more
    </.button>
    """
  end

  attr :schema, :map, required: true
  attr :glyphs, :map, required: true

  defp schema_view(assigns) do
    proposed? = assigns.schema.proposed_kinds != [] or assigns.schema.proposed_links != []
    declined? = assigns.schema.declined_kinds != [] or assigns.schema.declined_links != []
    assigns = assign(assigns, proposed?: proposed?, declined?: declined?)

    ~H"""
    <div id="memory-schema" class="grid gap-5">
      <section
        :if={@proposed?}
        id="schema-proposed"
        aria-labelledby="schema-proposed-h"
        class="rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
      >
        <div class="mb-3 flex items-center gap-2">
          <h2 id="schema-proposed-h" class="text-body font-semibold text-ink">
            Proposed schema changes
          </h2>
          <.badge tone={:turn}>
            {length(@schema.proposed_kinds) + length(@schema.proposed_links)}
          </.badge>
        </div>

        <ul class="divide-y divide-line">
          <li
            :for={kind <- @schema.proposed_kinds}
            id={"proposed-kind-" <> kind.key}
            class="flex flex-wrap items-center gap-3 py-3"
          >
            <span
              class="grid size-7 shrink-0 place-items-center rounded-md bg-well"
              aria-hidden="true"
            >
              <Glyphs.kind_glyph kind={Map.get(@glyphs, kind.key, :note)} class="size-3.5" />
            </span>
            <span class="min-w-0 flex-1">
              <span class="block text-body-sm font-semibold text-ink">
                {kind.label} <ObjectComponents.ref_after ref={kind.key} />
              </span>
              <span class="block text-meta text-graphite">
                Kind · {family_label(kind.family)}
              </span>
            </span>
            <.lamp kind="turn" variant={:text}>Needs review</.lamp>
            <div class="flex items-center gap-2">
              <.button
                id={"approve-kind-" <> kind.key}
                intent={:secondary}
                size="sm"
                phx-click="approve-kind"
                phx-value-key={kind.key}
              >
                Approve
              </.button>
              <.button
                id={"reject-kind-" <> kind.key}
                intent={:tertiary}
                size="sm"
                phx-click="reject-kind"
                phx-value-key={kind.key}
              >
                Reject
              </.button>
            </div>
          </li>

          <li
            :for={link <- @schema.proposed_links}
            id={"proposed-link-" <> link.key}
            class="flex flex-wrap items-center gap-3 py-3"
          >
            <span class="min-w-0 flex-1">
              <span class="block text-body-sm font-semibold text-ink">
                {link.label} <ObjectComponents.ref_after ref={link.key} />
              </span>
              <span class="block text-meta text-graphite">
                Link kind · {link_summary(link)}
              </span>
            </span>
            <.lamp kind="turn" variant={:text}>Needs review</.lamp>
            <div class="flex items-center gap-2">
              <.button
                id={"approve-link-kind-" <> link.key}
                intent={:secondary}
                size="sm"
                phx-click="approve-link-kind"
                phx-value-key={link.key}
              >
                Approve
              </.button>
              <.button
                id={"reject-link-kind-" <> link.key}
                intent={:tertiary}
                size="sm"
                phx-click="reject-link-kind"
                phx-value-key={link.key}
              >
                Reject
              </.button>
            </div>
          </li>
        </ul>
      </section>

      <section
        id="schema-kinds"
        aria-labelledby="schema-kinds-h"
        class="rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
      >
        <div class="mb-3 flex items-center gap-2">
          <h2 id="schema-kinds-h" class="text-body font-semibold text-ink">Approved kinds</h2>
          <.badge tone={:quiet}>{length(@schema.approved_kinds)}</.badge>
        </div>
        <ul class="divide-y divide-line">
          <li
            :for={kind <- @schema.approved_kinds}
            id={"approved-kind-" <> kind.key}
            class="flex items-center gap-3 py-2.5"
          >
            <span
              class="grid size-7 shrink-0 place-items-center rounded-md bg-well"
              aria-hidden="true"
            >
              <Glyphs.kind_glyph kind={Map.get(@glyphs, kind.key, :note)} class="size-3.5" />
            </span>
            <span class="min-w-0 flex-1">
              <span class="block text-body-sm font-semibold text-ink">
                {kind.label} <ObjectComponents.ref_after ref={kind.key} />
              </span>
              <span class="block text-meta text-graphite">{family_label(kind.family)}</span>
            </span>
            <.badge :if={Map.get(@schema.node_counts, kind.key, 0) > 0} tone={:quiet}>
              {Map.get(@schema.node_counts, kind.key, 0)}
            </.badge>
          </li>
        </ul>
      </section>

      <section
        id="schema-link-kinds"
        aria-labelledby="schema-link-kinds-h"
        class="rounded-xl border border-line bg-raised px-5 pt-4.5 pb-5 shadow-hairline"
      >
        <div class="mb-3 flex items-center gap-2">
          <h2 id="schema-link-kinds-h" class="text-body font-semibold text-ink">
            Approved link kinds
          </h2>
          <.badge tone={:quiet}>{length(@schema.approved_links)}</.badge>
        </div>
        <ul class="divide-y divide-line">
          <li
            :for={link <- @schema.approved_links}
            id={"approved-link-" <> link.key}
            class="flex items-center gap-3 py-2.5"
          >
            <span class="min-w-0 flex-1">
              <span class="block text-body-sm font-semibold text-ink">
                {link.label} <ObjectComponents.ref_after ref={link.key} />
              </span>
              <span class="block text-meta text-graphite">{link_summary(link)}</span>
            </span>
            <.badge :if={Map.get(@schema.fact_counts, link.key, 0) > 0} tone={:quiet}>
              {Map.get(@schema.fact_counts, link.key, 0)}
            </.badge>
          </li>
        </ul>
      </section>

      <details
        :if={@declined?}
        id="schema-declined"
        class="rounded-xl border border-line bg-raised px-5 py-3 shadow-hairline"
      >
        <summary class="cursor-pointer py-1 text-meta font-semibold text-ink-2">
          Declined proposals ({length(@schema.declined_kinds) + length(@schema.declined_links)})
        </summary>
        <ul class="mt-2 divide-y divide-line">
          <li
            :for={kind <- @schema.declined_kinds}
            id={"declined-kind-" <> kind.key}
            class="flex items-center gap-3 py-2"
          >
            <span class="min-w-0 flex-1 text-body-sm text-ink-2">
              {kind.label} <ObjectComponents.ref_after ref={kind.key} />
            </span>
            <.button
              id={"approve-declined-kind-" <> kind.key}
              intent={:tertiary}
              size="sm"
              phx-click="approve-kind"
              phx-value-key={kind.key}
            >
              Approve
            </.button>
          </li>
          <li
            :for={link <- @schema.declined_links}
            id={"declined-link-" <> link.key}
            class="flex items-center gap-3 py-2"
          >
            <span class="min-w-0 flex-1 text-body-sm text-ink-2">
              {link.label} <ObjectComponents.ref_after ref={link.key} />
            </span>
            <.button
              id={"approve-declined-link-" <> link.key}
              intent={:tertiary}
              size="sm"
              phx-click="approve-link-kind"
              phx-value-key={link.key}
            >
              Approve
            </.button>
          </li>
        </ul>
      </details>
    </div>
    """
  end
end
