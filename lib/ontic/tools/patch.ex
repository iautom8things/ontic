defmodule Ontic.Tools.Patch do
  @moduledoc "An explicit grant to submit a patch in the calling worker's own checkout."
  @behaviour Ontic.Tools
  import Ontic.Tools.Schema

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "patch.apply",
        "Submit a Git patch to your own worker checkout. If held, retry the same bytes with check_id after approval.",
        %{
          "patch" => str("Unified Git diff including its final newline."),
          "check_id" => str("The check returned with a hold.")
        },
        ["patch"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("patch.apply", %{"patch" => patch} = args, ctx) when map_size(args) <= 2 do
    if Map.keys(args) -- ["patch", "check_id"] == [] do
      case Ontic.Workers.Apply.submit(ctx.session.id, patch, args["check_id"]) do
        {:ok, refs} ->
          result = %{applied: true, decisions: refs}

          result =
            if refs != [],
              do:
                Map.put(
                  result,
                  :warning,
                  "Protected decision path(s) touched (warn-only): #{Enum.join(refs, ", ")}."
                ),
              else: result

          {:ok, result}

        {:held, id, ref} ->
          {:ok, %{applied: false, check_id: id, hold: ref}}

        {:error, reason} ->
          {:error, error_message(reason)}
      end
    else
      {:error, "Pass only patch and check_id."}
    end
  end

  def call("patch.apply", _, _), do: {:error, "Pass only patch and check_id."}

  defp error_message({:refused, message}) when is_binary(message), do: message

  defp error_message(:invalid_worker),
    do: "Only a live worker session with a checkout can apply patches through patch.apply."

  defp error_message(:invalid_patch),
    do:
      "The patch could not be parsed or applied cleanly. Provide a non-empty unified Git diff ending with a newline (no symlinks or disallowed modes)."

  defp error_message(:uncertified),
    do:
      "Enforce mode is active, but this worker launcher is not certified read-only. Switch preflight policy to warn or use a certified launcher."

  defp error_message(:dirty_or_invalid_worktree),
    do:
      "The worker checkout has uncommitted tracked edits or is not a valid Git worktree. Commit, stash, or revert tracked changes before calling patch.apply."

  defp error_message(:invalid_index),
    do: "The worktree's Git index could not be read or is not a regular file."

  defp error_message(:index_busy),
    do:
      "The Git index is locked by another process (index.lock exists). Wait for the other Git command to finish and retry patch.apply."

  defp error_message(:checkout_changed),
    do:
      "The worktree or Git index changed while preparing the patch. Re-check the checkout and retry patch.apply."

  defp error_message(:session_changed),
    do:
      "The worker session state or preflight policy changed during authorization. Retry patch.apply."

  defp error_message(:invalid_approval),
    do:
      "The check_id approval is missing, expired, already spent, or does not match these exact patch bytes, base tree, and decision rules."

  defp error_message(:publish_failed),
    do:
      "Git could not finalize the approved tree in the worktree. The patch's files are as they were. Check git status and retry."

  defp error_message(:not_restored),
    do:
      "The patch did not land, and Ontic could not put all of its files back, so some may be changed or missing. " <>
        "Restore them from Git before you retry. The originals are in a folder named .ontic-patch-* in the Git folder or beside the checkout."

  defp error_message(reason),
    do: "Ontic couldn't apply this patch. " <> Ontic.Reason.words(reason, "Applying a patch")
end
