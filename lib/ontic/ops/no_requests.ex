defmodule Ontic.Ops.NoRequests do
  @moduledoc "The Req adapter of a quiet boot (`Ontic.Application.quiet?/0`). It fails each request unsent."

  def run(request),
    do: {request, RuntimeError.exception("Ontic runs quiet and sends no requests")}
end
