defmodule Ontic.Evals.Folder do
  @moduledoc "A folder of eval tasks the owner added for one domain (`Ontic.Evals.Folders`)."
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_folders" do
    field :path, Ontic.Evals.FolderPath
    field :domain, Ecto.Enum, values: [:work, :personal]
    timestamps()
  end
end
