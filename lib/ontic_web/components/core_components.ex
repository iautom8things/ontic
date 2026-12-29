defmodule OnticWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  At first glance, this module may seem daunting, but its goal is to provide
  core building blocks for your application, such as tables, forms, and
  inputs. The components consist mostly of markup and are well-documented
  with doc strings and declarative assigns. You may customize and style
  them in any way you want, based on your application growth and needs.

  Styling is Tailwind utilities that read the look tokens through
  assets/css/app.css (bg-canvas, text-ink, rounded-md, p-3), so a look change
  restyles every component with no deploy. Useful references:

    * [Tailwind CSS](https://tailwindcss.com) - the foundational framework
      we build on. You will use it for layout, sizing, flexbox, grid, and
      spacing.

    * [Heroicons](https://heroicons.com) - see `icon/1` for usage.

    * [Phoenix.Component](https://hexdocs.pm/phoenix_live_view/Phoenix.Component.html) -
      the component system used by Phoenix. Some components, such as `<.link>`
      and `<.form>`, are defined there.

  """
  use Phoenix.Component
  use Gettext, backend: OnticWeb.Gettext

  @doc """
  The core button (ontic.web.shell.req.button_kinds). Pick its `intent` by
  what the action does, as docs/design/STYLE.md's button table says:

    * `:irreversible` - filled orange, only for the owner's irreversible call:
      Approve on a sign-off or a hold, Allow once, Thumbs up. It draws on
      the seed-only --o-safe-turn tokens, so no look can hide it.
    * `:primary` - filled ink, at most one per page: a form's submit or the
      main way forward
    * `:secondary` (the default) and `:reversible` - a thin outline and
      no fill, for an action that stands alone, reversible approvals included
    * `:tertiary` - text only: Show, Cancel, Ask, Open, and in a row of
      several every action but the one that leads
    * `:recovery` - Undo and Restore, on the seed-only --o-safe-* tokens

  `safe` draws a quiet (then bordered) or primary intent on the --o-safe-* tokens too, for
  the decision controls beside an irreversible call, such as Deny. On a delete
  Deny is the `:primary` one and the approval is bordered.

  Its states: keyboard focus rings it (app.css's :focus-visible); a
  disabled button dims and stops reacting to hover; a click LiveView is
  waiting on dims it with a wait cursor (app.css's .phx-click-loading).
  Every size is the 44 px hit target tall on the phone unless `dense`.
  `pressed` makes it a toggle with aria-pressed: `false` draws the
  intent and `true` gives it a stronger fill and an ink outline, so on and
  off differ without color. One choice among a few options is
  `segmented/1` in Controls.

  The element carries `data-kind` (turn, ink, quiet, ghost or safe: how
  it draws, which the button sweep reads) and `data-intent`. With
  `href`, `navigate` or `patch` it renders a link, and with
  `as="label"` a label, for an upload's file picker.

  ## Examples

      <.button intent={:primary} type="submit">Sign in</.button>
      <.button intent={:recovery} size="xs" phx-click="restore">Restore v3</.button>
      <.button navigate={~p"/"}>Back to Home</.button>
  """
  attr :intent, :atom,
    default: :secondary,
    values: [:irreversible, :primary, :secondary, :reversible, :tertiary, :recovery]

  attr :size, :string, default: "md", values: ~w(xs sm md lg)
  attr :pressed, :any, default: nil, values: [nil, false, true]
  attr :safe, :boolean, default: false
  attr :dense, :boolean, default: false, doc: "keeps the drawn height on the phone too"
  attr :floating, :boolean, default: false, doc: "an opaque fill, for a quiet button over content"
  attr :as, :string, default: "button", values: ~w(button label)
  attr :class, :any, default: nil

  attr :rest, :global,
    include: ~w(href navigate patch method target rel download name value disabled form type for)

  slot :inner_block, required: true

  def button(%{rest: rest} = assigns) do
    assigns =
      assign(assigns,
        kind: kind(assigns.intent),
        aria_pressed: assigns.pressed != nil && to_string(assigns.pressed != false),
        classes: [
          button_base(),
          button_size(assigns.size),
          !assigns.dense && "max-desk:min-h-(--o-hit)",
          if(assigns.floating,
            do: floating_look(),
            else: button_look(assigns.intent, assigns.pressed, assigns.safe)
          ),
          assigns.class
        ]
      )

    cond do
      rest[:href] || rest[:navigate] || rest[:patch] ->
        ~H"""
        <.link class={@classes} data-kind={@kind} data-intent={@intent} {@rest}>
          {render_slot(@inner_block)}
        </.link>
        """

      assigns.as == "label" ->
        ~H"""
        <label class={@classes} data-kind={@kind} data-intent={@intent} {@rest}>
          {render_slot(@inner_block)}
        </label>
        """

      true ->
        ~H"""
        <button
          class={@classes}
          data-kind={@kind}
          data-intent={@intent}
          aria-pressed={@aria_pressed}
          {@rest}
        >
          {render_slot(@inner_block)}
        </button>
        """
    end
  end

  defp kind(:irreversible), do: "turn"
  defp kind(:primary), do: "ink"
  defp kind(:tertiary), do: "ghost"
  defp kind(:recovery), do: "safe"
  defp kind(_bordered), do: "quiet"

  defp button_base do
    "o-button border " <>
      "transition duration-(--o-dur-fast) ease-out " <>
      "not-disabled:active:scale-98 disabled:cursor-not-allowed disabled:opacity-50"
  end

  # No size but lg reads larger than a meta line, so a button is never
  # louder than the title it acts on.
  defp button_size("md"), do: "min-h-(--o-control) rounded-md px-3.5 text-meta"

  defp button_size("sm"),
    do: "min-h-(--o-control-sm) rounded-md px-3 text-meta"

  defp button_size("xs"),
    do: "min-h-(--o-control-xs) rounded-sm px-2.5 text-meta"

  defp button_size("lg"), do: "min-h-12 rounded-xl px-4 text-body"

  # Hover is only for a button that can act: not-disabled:hover: keeps a
  # disabled one still (the hover_without_enabled rule of the controls lint).
  defp button_look(_intent, true, _safe),
    do: "border-ink bg-control-on font-medium text-ink"

  defp button_look(:irreversible, _pressed, _safe),
    do:
      "border-transparent bg-safe-turn font-semibold text-safe-on-turn not-disabled:hover:opacity-90"

  defp button_look(:primary, _pressed, true),
    do:
      "border-transparent bg-safe-ink font-semibold text-safe-canvas not-disabled:hover:opacity-90"

  defp button_look(:primary, _pressed, _safe),
    do: "border-transparent bg-ink font-semibold text-canvas not-disabled:hover:bg-ink-press"

  defp button_look(:tertiary, _pressed, _safe),
    do:
      "border-transparent font-medium text-ink-2 not-disabled:hover:bg-hover not-disabled:hover:text-ink"

  defp button_look(:recovery, _pressed, _safe),
    do:
      "border-safe-ink bg-safe-canvas font-semibold text-safe-ink not-disabled:hover:bg-safe-ink not-disabled:hover:text-safe-canvas"

  defp button_look(_bordered, _pressed, true),
    do: "border-safe-ink bg-safe-canvas font-semibold text-safe-ink not-disabled:hover:opacity-80"

  # The outline is thin and the words carry the button. The full edge comes
  # back for who asks for more contrast.
  defp button_look(_quiet, _pressed, false),
    do:
      "border-control-edge contrast-more:border-edge font-medium text-ink-2 not-disabled:hover:border-edge not-disabled:hover:bg-hover not-disabled:hover:text-ink aria-expanded:bg-hover aria-expanded:text-ink"

  # Text would show through a button with no fill, so what floats is opaque and outlined.
  defp floating_look,
    do: "border-edge bg-raised font-medium text-ink not-disabled:hover:border-ink-2"

  @doc """
  The one text field, textarea, select and checkbox
  (ontic.web.shell.req.field_states), with its label and errors.

  A `Phoenix.HTML.FormField` may be passed as argument, which is used to
  retrieve the input name, id, and values. Otherwise all attributes may be
  passed explicitly. `type="select"` renders a `<select>` from
  `options`; a page uses Controls' `picker/1` or `filter_bar/1` instead (the
  native_select rule of the controls lint). `type="checkbox"` renders a
  boolean.

  Every field draws its boundary with `edge` (3:1 on every surface), is the
  44 px hit target tall and reads at 16 px on the phone, and keeps app.css's
  keyboard focus ring. Its states: `errors` turn the edge stuck and list
  under it; `dirty` puts a turn-ink bar on its leading edge and sets
  `data-dirty`, for a value typed but not saved; `disabled` dims it; a
  `readonly` text field sits on well with a hairline, as a value that
  cannot change.
  `size="sm"` draws it compact, as in the chip editor. `class` adds
  layout and type (width, height, font) and never replaces that look;
  `bare` renders the field alone, with no wrapper, label or errors, for a
  field inside a row of its own.

  ## Examples

  ```heex
  <.input field={@form[:email]} type="email" />
  <.input name="my-input" errors={["oh no!"]} />
  <.input field={@form[:user_type]} type="select" options={["Admin": "admin", "User": "user"]} />
  ```
  """
  attr :id, :any, default: nil
  attr :name, :any
  attr :label, :string, default: nil
  attr :value, :any

  attr :type, :string,
    default: "text",
    values: ~w(checkbox color date datetime-local email file month number password
               search select tel text textarea time url week hidden)

  attr :field, Phoenix.HTML.FormField,
    doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :errors, :list, default: []
  attr :checked, :boolean, doc: "the checked flag for checkbox inputs"
  attr :prompt, :string, default: nil, doc: "the prompt for select inputs"
  attr :options, :list, doc: "the options to pass to Phoenix.HTML.Form.options_for_select/2"
  attr :multiple, :boolean, default: false, doc: "the multiple flag for select inputs"
  attr :size, :string, default: "md", values: ~w(md sm)
  attr :dirty, :boolean, default: false, doc: "a value typed and not saved"
  attr :bare, :boolean, default: false, doc: "the field alone, with no wrapper, label or errors"
  attr :class, :any, default: nil, doc: "layout and type added to the field's own look"

  attr :rest, :global,
    include:
      ~w(accept autocomplete autocorrect capture cols disabled form list max maxlength min minlength
                multiple pattern placeholder readonly required rows size step)

  def input(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id)
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> assign_new(:name, fn -> if assigns.multiple, do: field.name <> "[]", else: field.name end)
    |> assign_new(:value, fn -> field.value end)
    |> input()
  end

  def input(%{type: "hidden"} = assigns) do
    ~H"""
    <input type="hidden" id={@id} name={@name} value={@value} {@rest} />
    """
  end

  def input(%{type: "checkbox"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Phoenix.HTML.Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div class="mb-2">
      <label for={@id}>
        <input
          type="hidden"
          name={@name}
          value="false"
          disabled={@rest[:disabled]}
          form={@rest[:form]}
        />
        <span class="flex items-center gap-2 text-body-sm">
          <input
            type="checkbox"
            id={@id}
            name={@name}
            value="true"
            checked={@checked}
            class={["size-4 rounded-xs border-edge accent-ink", @class]}
            {@rest}
          />{@label}
        </span>
      </label>
      <.field_error :for={msg <- @errors}>{msg}</.field_error>
    </div>
    """
  end

  def input(%{bare: false} = assigns) do
    ~H"""
    <div class="mb-2">
      <label for={@id}>
        <span :if={@label} class="mb-1 block text-meta font-semibold text-ink-2">{@label}</span>
        {input(%{assigns | bare: true})}
      </label>
      <.field_error :for={msg <- @errors}>{msg}</.field_error>
    </div>
    """
  end

  def input(%{type: "select"} = assigns) do
    ~H"""
    <select
      id={@id}
      name={@name}
      class={field_class(assigns)}
      data-dirty={@dirty}
      multiple={@multiple}
      {@rest}
    >
      <option :if={@prompt} value="">{@prompt}</option>
      {Phoenix.HTML.Form.options_for_select(@options, @value)}
    </select>
    """
  end

  # autosize (app.css) reads --rows as the least height, and the browser
  # grows the field with its text, so no keystroke measures the page.
  def input(%{type: "textarea"} = assigns) do
    ~H"""
    <textarea
      id={@id}
      name={@name}
      class={["autosize", field_class(assigns)]}
      style={"--rows: #{@rest[:rows] || 2}"}
      data-dirty={@dirty}
      {@rest}
    >{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
    """
  end

  # All other inputs text, datetime-local, url, password, etc. are handled here...
  def input(assigns) do
    ~H"""
    <input
      type={@type}
      name={@name}
      id={@id}
      value={Phoenix.HTML.Form.normalize_value(@type, @value)}
      class={field_class(assigns)}
      data-dirty={@dirty}
      {@rest}
    />
    """
  end

  # The field's look: an edge boundary (stuck with errors), a turn-ink
  # leading bar when dirty, the hit height on the phone (rows set a
  # textarea's). Nothing hides the
  # outline, so app.css's :focus-visible ring shows (the focus_outline_none
  # rule of the controls lint).
  defp field_class(assigns) do
    [
      assigns.type != "select" &&
        "read-only:cursor-default read-only:border-line read-only:bg-well read-only:text-ink-2",
      !width?(assigns.class) && "w-full",
      "rounded-md border bg-raised text-ink placeholder:text-graphite",
      "transition-colors duration-(--o-dur-fast)",
      "disabled:cursor-not-allowed disabled:opacity-50",
      field_size(assigns.type, assigns.size),
      if(assigns.errors != [], do: "border-stuck", else: "border-edge"),
      assigns.dirty && "border-l-3 border-l-turn-ink",
      assigns.class
    ]
  end

  # A width the caller gives (w-32, w-auto) replaces the full width.
  defp width?(class) do
    [class] |> List.flatten() |> Enum.any?(&(is_binary(&1) and &1 =~ ~r/(^|\s)w-/))
  end

  # A textarea's rows set its least height; every other field is the
  # control height, and 48 px on the phone at body size, so a field reads
  # taller than the 44 px buttons beside it (docs/design/STYLE.md, Phone
  # rows).
  defp field_size("textarea", "md"), do: "px-3 py-2 text-body-sm"
  defp field_size("textarea", "sm"), do: "px-2.5 py-1 text-meta"

  defp field_size(_type, "md"),
    do: "min-h-(--o-control) px-3 py-2 text-body-sm max-desk:min-h-12"

  defp field_size(_type, "sm"),
    do: "min-h-(--o-control-sm) px-2.5 py-1 text-meta max-desk:min-h-(--o-hit)"

  @doc "A form error under its field, as `input/1` and Controls' `picker/1` draw it."
  slot :inner_block, required: true

  def field_error(assigns) do
    ~H"""
    <p class="mt-1.5 flex items-center gap-2 text-meta text-stuck-ink">
      <.icon name="hero-exclamation-circle" class="size-5" />
      {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  Renders a header with title.
  """
  slot :inner_block, required: true
  slot :subtitle
  slot :actions

  def header(assigns) do
    ~H"""
    <header class={[@actions != [] && "flex items-center justify-between gap-6", "pb-4"]}>
      <div>
        <h1 class="text-lead font-semibold">
          {render_slot(@inner_block)}
        </h1>
        <p :if={@subtitle != []} class="text-meta text-graphite">
          {render_slot(@subtitle)}
        </p>
      </div>
      <div class="flex-none">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc """
  Renders a table with generic styling.

  ## Examples

      <.table id="users" rows={@users}>
        <:col :let={user} label="id">{user.id}</:col>
        <:col :let={user} label="username">{user.username}</:col>
      </.table>
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :row_id, :any, default: nil, doc: "the function for generating the row id"
  attr :row_click, :any, default: nil, doc: "the function for handling phx-click on each row"

  attr :row_item, :any,
    default: &Function.identity/1,
    doc: "the function for mapping each row before calling the :col and :action slots"

  slot :col, required: true do
    attr :label, :string
  end

  slot :action, doc: "the slot for showing user actions in the last table column"

  def table(assigns) do
    assigns =
      with %{rows: %Phoenix.LiveView.LiveStream{}} <- assigns do
        assign(assigns, row_id: assigns.row_id || fn {id, _item} -> id end)
      end

    ~H"""
    <table class="w-full text-left text-meta">
      <thead>
        <tr>
          <th :for={col <- @col}>{col[:label]}</th>
          <th :if={@action != []}>
            <span class="sr-only">{gettext("Actions")}</span>
          </th>
        </tr>
      </thead>
      <tbody id={@id} phx-update={is_struct(@rows, Phoenix.LiveView.LiveStream) && "stream"}>
        <tr :for={row <- @rows} id={@row_id && @row_id.(row)}>
          <td
            :for={col <- @col}
            phx-click={@row_click && @row_click.(row)}
            class={@row_click && "hover:cursor-pointer"}
          >
            {render_slot(col, @row_item.(row))}
          </td>
          <td :if={@action != []} class="w-0 font-semibold">
            <div class="flex gap-4">
              <%= for action <- @action do %>
                {render_slot(action, @row_item.(row))}
              <% end %>
            </div>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  @doc """
  Renders a data list.

  ## Examples

      <.list>
        <:item title="Title">{@post.title}</:item>
        <:item title="Views">{@post.views}</:item>
      </.list>
  """
  slot :item, required: true do
    attr :title, :string, required: true
  end

  def list(assigns) do
    ~H"""
    <ul class="divide-y divide-line">
      <li :for={item <- @item} class="flex gap-4 py-3">
        <div class="flex-1">
          <div class="font-bold">{item.title}</div>
          <div>{render_slot(item)}</div>
        </div>
      </li>
    </ul>
    """
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are extracted from the `deps/heroicons` directory and bundled within
  your compiled app.css by the plugin in `assets/vendor/heroicons.js`.

  ## Examples

      <.icon name="hero-x-mark" />
      <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :any, default: "size-4"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} />
    """
  end

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(OnticWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(OnticWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc """
  Translates the errors for a field from a keyword list of errors.
  """
  def translate_errors(errors, field) when is_list(errors) do
    for {^field, {msg, opts}} <- errors, do: translate_error({msg, opts})
  end
end
