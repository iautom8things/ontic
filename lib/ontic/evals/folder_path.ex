defmodule Ontic.Evals.FolderPath do
  @moduledoc """
  An Ecto type for the path of a folder of tasks. Ontic's own example comes with
  each build, in that build's folder, and the build is deleted some updates later.
  So a stored path to the example of any build is read as the one of the build
  that runs. Every other path is read as it was written.
  """
  use Ecto.Type

  @example "priv/evals/example"

  @doc "The folder of Ontic's example in the build that runs."
  @spec example() :: Path.t()
  def example, do: Ontic.Env.get(:evals_example) || Application.app_dir(:ontic, @example)

  @impl Ecto.Type
  def type, do: :string

  @impl Ecto.Type
  def cast(path), do: if(is_binary(path), do: {:ok, path}, else: :error)

  @impl Ecto.Type
  def load(path),
    do: {:ok, if(path =~ ~r"/lib/ontic(-[^/]+)?/#{@example}/?\z", do: example(), else: path)}

  @impl Ecto.Type
  def dump(path), do: cast(path)
end
