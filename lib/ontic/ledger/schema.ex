defmodule Ontic.Ledger.Schema do
  @moduledoc """
  Declares how the ledger treats an Ecto schema. Every audited table, and every
  table an agent tool writes, uses it:

      use Ontic.Ledger.Schema,
        agent_writable: [:ask, :what],
        system_only: [:via, :diff],
        topics: ["look"]

    * `:agent_writable` - string, text and jsonb fields an agent or a backfill
      extractor may write. `Ontic.Ledger.transact/4` screens their text
      through `Ontic.Secrets` before it opens the transaction.
    * `:system_only` - string, text and jsonb fields only Ontic writes.
    * `:audited` - whether the table sits on the audited list (default true),
      so it must carry the ledger triggers.
    * `:topics` - where `Ontic.Ledger.Listener` announces a committed change
      to the table: a topic name, or `:project` for `project:<id>` per project
      the change touched.

  Every string, text and jsonb field must sit in exactly one of the two lists;
  `check_fields/1` fails naming the table and the field otherwise. Later
  stages add tables by declaring their schemas here, never by editing
  lib/ontic/ledger/.
  """

  @doc false
  defmacro __using__(opts) do
    quote do
      @ontic_ledger unquote(opts)

      @doc false
      def __ledger__(:agent_writable), do: Keyword.get(@ontic_ledger, :agent_writable, [])
      def __ledger__(:system_only), do: Keyword.get(@ontic_ledger, :system_only, [])
      def __ledger__(:audited?), do: Keyword.get(@ontic_ledger, :audited, true)
      def __ledger__(:topics), do: Keyword.get(@ontic_ledger, :topics, [])
    end
  end

  @doc "Every compiled schema of the :ontic application that declares itself here."
  @spec modules() :: [module()]
  def modules do
    {:ok, modules} = :application.get_key(:ontic, :modules)
    Enum.filter(modules, &declared?/1)
  end

  @doc "Whether `module` declares itself with `use Ontic.Ledger.Schema`."
  @spec declared?(module()) :: boolean()
  def declared?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :__ledger__, 1)
  end

  @doc "The table names on the audited list."
  @spec audited_tables([module()]) :: [String.t()]
  def audited_tables(modules \\ modules()) do
    for module <- modules, module.__ledger__(:audited?), uniq: true, do: table(module)
  end

  @doc "The table a schema writes."
  @spec table(module()) :: String.t()
  def table(module), do: module.__schema__(:source)

  @doc "\"table.field\", the name flags and errors use for a field."
  @spec field_name(module(), atom()) :: String.t()
  def field_name(module, field), do: "#{table(module)}.#{field}"

  @doc "Whether `field` of `module` is declared agent-writable."
  @spec agent_writable?(module(), atom()) :: boolean()
  def agent_writable?(module, field) do
    declared?(module) and field in module.__ledger__(:agent_writable)
  end

  @doc """
  The topics a committed change to `table` reaches, as declared by its
  schema: a topic name, or `:project`.
  """
  @spec topics(String.t(), [module()]) :: [String.t() | :project]
  def topics(table, modules \\ modules()) do
    for module <- modules,
        table(module) == table,
        topic <- module.__ledger__(:topics),
        uniq: true,
        do: topic
  end

  @doc """
  The field declaration check. Returns `:ok`, or `{:error, problems}` where
  each problem is `{table, field, why}`: `:undeclared` for a string, text or
  jsonb field in neither list, `:declared_twice` for one in both, and
  `:unknown_field` for a declared name the schema does not have.
  """
  @spec check_fields([module()]) :: :ok | {:error, [{String.t(), atom(), atom()}]}
  def check_fields(modules \\ modules()) do
    case Enum.flat_map(modules, &field_problems/1) do
      [] -> :ok
      problems -> {:error, problems}
    end
  end

  defp field_problems(module) do
    writable = module.__ledger__(:agent_writable)
    system = module.__ledger__(:system_only)
    fields = module.__schema__(:fields)
    table = table(module)

    undeclared =
      for field <- fields,
          text_type?(module.__schema__(:type, field)),
          field not in writable and field not in system,
          do: {table, field, :undeclared}

    twice = for field <- writable, field in system, do: {table, field, :declared_twice}

    unknown =
      for field <- writable ++ system, field not in fields, do: {table, field, :unknown_field}

    undeclared ++ twice ++ unknown
  end

  defp text_type?(:string), do: true
  defp text_type?(:map), do: true
  defp text_type?({:map, _}), do: true
  defp text_type?({:array, inner}), do: text_type?(inner)
  defp text_type?({:parameterized, {Ecto.Enum, _}}), do: true
  defp text_type?({:parameterized, {Ontic.Compat.LegacyOwner, _}}), do: true
  defp text_type?({:parameterized, {Ecto.Embedded, _}}), do: true
  defp text_type?(_type), do: false
end
