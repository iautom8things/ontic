defmodule Ontic.Ontology.TruthSnapshot.Files do
  @moduledoc false

  def write(file, bytes) do
    parent = Path.dirname(file)
    temp = file <> "." <> Ecto.UUID.generate()

    with :ok <- File.mkdir_p(parent),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(parent),
         :ok <- File.write(temp, bytes, [:exclusive]) do
      try do
        File.rename(temp, file)
      after
        File.rm(temp)
      end
    else
      {:ok, _} -> {:error, :unsafe_directory}
      error -> error
    end
  end
end
