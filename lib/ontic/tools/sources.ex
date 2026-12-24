defmodule Ontic.Tools.Sources do
  @moduledoc """
  The sources family (`Ontic.Sources`):

    * `sources.read` reads one source's text live and stores nothing
      (ontic.backfill.sources_read_live), within the session's read scope
      (ontic.domains.req.scoped_reads): a file only under an approved
      artifact location. Jira reads run only for a session on a work
      profile.
    * `sources.search` searches the Slack channels on a project's approved
      list live and stores nothing (ontic.backfill.sources_search_live). Its
      message names each channel it could not search ahead of the count, so
      a failed search never reads as no match.
    * `sources.refresh` adds what is newer than each approved source's
      high-water mark and reports it; only a session's call runs it
      (ontic.backfill.refresh_on_ask_only). Its message names each source
      that failed and why, one line each, ahead of what it added, so a
      refused source never reads as one with nothing new
      (ontic.platform.refused_read_shown).
    * `sources.propose_list` writes the Proposed sources object, a
      `handover_step` pending item only the owner approves
      (ontic.backfill.source_list_approved_by_owner).
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.{Projects, Sources}
  alias Ontic.Tools.{Context, Render}

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "sources.read",
        "Read one source's text live: a Slack message or thread, a Jira issue, a bw ticket, an upload or a file. Nothing is stored. Name it by its source id, as ontology.explain shows it, or by kind and where it is. Jira reads run only on #{Ontic.Identity.jira_profile()}.",
        %{
          "source" => str("A source's id."),
          "kind" =>
            enum(~w(slack jira bw upload artifacts), "Or the source's kind, with where it is."),
          "channel" => str("Slack: the channel id."),
          "ts" => str("Slack: the message ts."),
          "thread_ts" => str("Slack: the thread's root ts, to read the whole thread."),
          "key" => str("Jira: the issue key, such as TRI-42."),
          "board" => str("bw: the board's absolute path."),
          "id" => str("bw: the ticket id."),
          "upload" => str("An upload's id."),
          "path" =>
            str("A .md, .txt or .vtt file's absolute path, under an approved artifact location.")
        }
      ),
      tool(
        "sources.search",
        "Search the Slack channels on a project's approved source list, live, with Slack's own search. Nothing is stored. Each match shows only the first 160 characters of its message, so the words you searched for may not be in the text: cut says when there is more. To read a match in full, call sources.read with kind slack and its channel, ts and thread_ts. Leave ts out to read its whole thread. Use the few plain words the message would hold.",
        %{
          "q" => str("The words to look for. in: is ignored; use channel."),
          "project" => str("The project's slug or id. Default: this session's project."),
          "channel" =>
            str("Search only this channel, by the id it has on the list. Default: all of them."),
          "before" => str("Only messages before this date, such as 2026-12-04."),
          "after" => str("Only messages after this date, such as 2026-12-04.")
        },
        ["q"]
      ),
      tool(
        "sources.refresh",
        "Look for what is new in a project's approved sources since the last look, add each new message, issue, ticket or file as a source, and report what was added. A second call with nothing new adds nothing. Jira refreshes run only on #{Ontic.Identity.jira_profile()}.",
        %{
          "project" => str("The project's slug or id. Default: this session's project."),
          "kinds" =>
            strs("Only these kinds of source: slack, jira, bw or artifacts. Default: all.")
        }
      ),
      tool(
        "sources.propose_list",
        "Propose the sources the backfill should read for a project: Slack channels, one Jira filter, bw boards and artifact locations, each with why you picked it. A bw source names a board bw.list names (call bw.list with no board to see them), never the folder a session ran in: a path with no bw board is refused. It becomes one item #{Ontic.Identity.display_name()} approves on the Handover tab; only they can approve it. A newer proposal replaces one still waiting.",
        %{
          "project" => str("The project's slug or id. Default: this session's project."),
          "sources" =>
            objects(
              %{
                "kind" => enum(Sources.kinds(), "slack, jira, bw or artifacts."),
                "name" =>
                  str(
                    "The channel (#name), the JQL filter, a board's absolute path from bw.list, or the location's path."
                  ),
                "id" => str("Slack: the channel id, such as C07TRIAGE."),
                "reason" => str("Why this source holds what the project needs.")
              },
              "The sources, each with why it was picked.",
              ["kind", "name", "reason"]
            )
        },
        ["sources"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("sources.read", args, ctx) do
    spec =
      args
      |> Map.take(~w(source kind channel ts thread_ts key board id upload path))
      |> Map.reject(fn {_k, v} -> v in [nil, ""] end)

    with {:ok, read} <- Sources.read(spec, scope: ctx.scope, profile: ctx.session.profile) do
      {:ok, Map.put(read, :message, "Read live; nothing was stored.")}
    end
  end

  def call("sources.search", args, ctx) do
    opts = for key <- [:channel, :before, :after], do: {key, optional(args, "#{key}")}

    with {:ok, q} <- required(args, "q"),
         {:ok, project} <- project(ctx, args),
         {:ok, found} <- Sources.search(project, q, opts) do
      {:ok, Map.put(found, :message, search_message(found))}
    end
  end

  def call("sources.refresh", args, ctx) do
    kinds =
      case strings(args, "kinds") do
        [] -> nil
        kinds -> kinds
      end

    with {:ok, project} <- project(ctx, args),
         {:ok, report} <-
           Sources.refresh(project, actor: ctx.actor, profile: ctx.session.profile, kinds: kinds) do
      {:ok,
       %{
         added:
           Enum.map(
             report.added,
             &%{
               source: &1.id,
               source_id: &1.id,
               kind: &1.kind,
               locator: &1.locator,
               observed_at: &1.observed_at
             }
           ),
         refused: report.refused,
         failed: report.failed,
         message: refresh_message(report)
       }}
    else
      {:error, reason} -> {:error, Render.error(reason)}
    end
  end

  def call("sources.propose_list", args, ctx) do
    sources = if is_list(args["sources"]), do: args["sources"], else: []

    with {:ok, project} <- project(ctx, args) do
      case Sources.propose_list(ctx.actor, project, sources) do
        {:ok, list} ->
          {:ok,
           %{
             source_list: list.id,
             item: list.item_id,
             sources: list.sources,
             message:
               "Proposed #{length(list.sources)} sources. #{Ontic.Identity.display_name()} approves them on the Handover tab."
           }}

        {:error, :approved} ->
          {:error, "#{project.name}'s source list is already approved."}

        {:error, :no_sources} ->
          {:error, "Name at least one source."}

        {:error, {:bad_source, _source}} ->
          {:error,
           "Each source needs a kind (slack, jira, bw or artifacts), a name and a reason."}

        {:error, reason} ->
          {:error, Render.error(reason)}
      end
    end
  end

  defp search_message(%{matches: matches, total: total, failed: failed}) do
    count =
      case {length(matches), failed} do
        {0, []} ->
          ["No message matched."]

        {0, _failed} ->
          []

        {n, _failed} when n < total ->
          ["#{n} of #{total} matches. Narrow the search for the rest."]

        {1, _failed} ->
          ["1 match."]

        {n, _failed} ->
          ["#{n} matches."]
      end

    Enum.join(failure_lines(failed) ++ count, "\n")
  end

  defp refresh_message(%{added: added, failed: failed}) do
    news =
      case {length(added), failed} do
        {0, []} -> ["Nothing new since the last look."]
        {0, _failed} -> []
        {1, _failed} -> ["1 new source."]
        {n, _failed} -> ["#{n} new sources."]
      end

    Enum.join(failure_lines(failed) ++ news, "\n")
  end

  defp failure_lines([]), do: []

  defp failure_lines(failed) do
    heading =
      if match?([_], failed), do: "1 source failed:", else: "#{length(failed)} sources failed:"

    [heading | Enum.map(failed, &"#{&1.source}: #{Render.error(&1.reason)}")]
  end

  defp project(%Context{} = ctx, args) do
    case optional(args, "project") do
      nil ->
        case ctx.session.project_id do
          nil -> {:error, "Name a project: this session has none."}
          _id -> Context.session_project(ctx)
        end

      ref ->
        case Projects.get_by_id_or_slug(ref, as: Context.read_scope(ctx)) do
          nil -> {:error, "No project #{ref} is visible to this session."}
          project -> {:ok, project}
        end
    end
  end
end
