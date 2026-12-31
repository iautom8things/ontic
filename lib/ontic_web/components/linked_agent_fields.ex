defmodule OnticWeb.Components.LinkedAgentFields do
  @moduledoc """
  The fields of an agent's definition that a sheet here changes on a linked machine: its
  instructions, login, model, effort and Run free. `OnticWeb.Components.LinkedAgentSheet` edits
  an agent with them and `OnticWeb.Components.LinkedNewAgent` makes one.
  """
  use OnticWeb, :html

  alias Ontic.Harness.Models

  @type choices :: %{
          :logins => [OnticWeb.ThreadLive.RemoteAgent.login()],
          :login => String.t(),
          optional(atom()) => term()
        }

  @doc "`form` with `params`. A model and effort that a new login does not offer go to what it does."
  @spec change(map(), map(), choices()) :: map()
  def change(was, params, choices) do
    form = was |> Map.merge(params) |> Map.update!("instructions", &lines/1)
    if form["login"] == was["login"], do: form, else: fit(form, choices)
  end

  defp fit(form, choices) do
    login = login(choices, form["login"])
    model = if Enum.any?(login.models, &(&1.id == form["model"])), do: form["model"]
    effort = if form["effort"] in login.efforts, do: form["effort"], else: ""
    first = with [first | _] <- login.models, do: first.id, else: ([] -> "")
    Map.merge(form, %{"login" => login.value, "model" => model || first, "effort" => effort})
  end

  defp login(choices, value),
    do:
      Enum.find(choices.logins, &(&1.value == value)) ||
        Enum.find(choices.logins, &(&1.value == choices.login))

  # A browser sends a field's line breaks as CRLF.
  defp lines(text), do: String.replace(text, "\r\n", "\n")

  attr :id, :string, required: true
  attr :form, :map, required: true
  attr :choices, :map, required: true, doc: "the logins, each with its models and efforts"
  attr :saved, :map, default: nil, doc: "the agent as it is saved, whose changed fields show it"
  attr :target, :any, required: true, doc: "takes pick_permission"

  def definition_fields(assigns) do
    assigns = assign(assigns, :login, login(assigns.choices, assigns.form["login"]))

    ~H"""
    <div>
      <label for={@id <> "-instructions"} class="mb-1 block text-meta font-semibold text-ink">
        Instructions
      </label>
      <.input
        bare
        type="textarea"
        id={@id <> "-instructions"}
        name="instructions"
        value={@form["instructions"]}
        data-saved={@saved && @saved.instructions}
        rows="10"
        phx-debounce="200"
        dirty={@saved != nil and @form["instructions"] != @saved.instructions}
        class="px-3 py-2 text-body-sm"
      />
    </div>
    <div class="grid grid-cols-2 gap-3">
      <.picker
        id={@id <> "-login"}
        name="login"
        label="Login"
        value={@login.value}
        saved={@saved && @saved.login}
        options={for l <- @choices.logins, do: {l.label, l.value}}
        dirty={@saved != nil and @login.value != @saved.login}
        class="col-span-full"
        label_class="mb-1 block text-meta font-semibold text-ink"
      />
      <.picker
        id={@id <> "-model"}
        name="model"
        label="Model"
        value={@form["model"]}
        saved={@saved && @saved.model}
        options={for m <- @login.models, do: {m.label, m.id}}
        dirty={@saved != nil and @form["model"] != @saved.model}
        class=""
        label_class="mb-1 block text-meta font-semibold text-ink"
      />
      <.picker
        id={@id <> "-effort"}
        name="effort"
        label="Effort"
        value={@form["effort"]}
        saved={@saved && @saved.effort}
        options={for level <- [nil | @login.efforts], do: {Models.effort_label(level), level || ""}}
        dirty={@saved != nil and @form["effort"] != @saved.effort}
        class=""
        label_class="mb-1 block text-meta font-semibold text-ink"
      />
    </div>
    <div class="flex items-center justify-between gap-4">
      <div class="min-w-0">
        <label
          for={@id <> "-permission"}
          class="cursor-pointer text-meta font-semibold text-ink"
        >
          Run free
        </label>
        <p class="text-caption text-graphite">
          {if @form["permission"] == "run_free",
            do: "Tools run without asking you.",
            else: "Tool calls wait for you to allow them."}
        </p>
      </div>
      <.switch
        id={@id <> "-permission"}
        on={@form["permission"] == "run_free"}
        label="Run free"
        phx-click="pick_permission"
        phx-target={@target}
        phx-value-permission={if @form["permission"] == "run_free", do: "ask", else: "run_free"}
      />
    </div>
    """
  end
end
