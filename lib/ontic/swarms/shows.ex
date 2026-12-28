defmodule Ontic.Swarms.Shows do
  @moduledoc """
  The pictures and changed files that a post holds (ontic.swarms.shows).

  A post names a picture by the id that its author's tool answered, and a changed file
  by its path as `Ontic.Swarms.changes/1` lists it for the author. Neither is ever
  opened as a path. What a page needs to draw it is kept with the post, so reading a
  board opens no file. `machine` names the linked machine that has it, nil for this one.
  """
  alias Ontic.{Attachments, Swarms}
  alias Ontic.Sessions.Session
  alias Ontic.Swarms.{Member, Post}

  @most 4

  @type image :: %{
          kind: :image,
          id: String.t(),
          name: String.t(),
          mime: String.t(),
          width: pos_integer() | nil,
          height: pos_integer() | nil,
          machine: String.t() | nil
        }
  @type change :: %{
          kind: :change,
          path: String.t(),
          status: atom(),
          added: non_neg_integer() | nil,
          deleted: non_neg_integer() | nil,
          machine: String.t() | nil
        }
  @type t :: image() | change()

  @doc "What `names` stand for, each checked against the author. One that is not theirs refuses all."
  @spec find(Member.t() | :owner, [String.t()]) :: {:ok, [t()]} | {:error, String.t()}
  def find(_author, []), do: {:ok, []}
  def find(:owner, _names), do: {:error, "Only a member can add pictures and files to a post."}

  def find(_author, names) when length(names) > @most,
    do: {:error, "A post holds at most #{@most} pictures and files, so nothing was written."}

  def find(%Member{} = author, names) do
    session = Swarms.session(author)

    {images, paths} =
      names |> Enum.uniq() |> Enum.split_with(&(session && picture?(session, &1)))

    changed = if paths == [], do: %{}, else: changed(author)
    found = Enum.map(images, &image/1) ++ Enum.map(paths, &changed[&1])

    case for {name, nil} <- Enum.zip(images ++ paths, found), do: name do
      [] ->
        {:ok, found}

      [name | _] ->
        {:error,
         "#{name} is no picture you have shown and no file your branch changed, so nothing was written. " <>
           "Name a picture by the id its tool gave you, and commit a file before you name it."}
    end
  end

  defp picture?(%Session{} = session, id),
    do: Attachments.in_scope?(%{id: id}, Attachments.scope(session))

  defp image(id) do
    with {:ok, bytes, "image/" <> _ = mime} <- Attachments.read(id, false),
         {:ok, ext, width, height} <- Attachments.inspect_image(bytes) do
      %{
        kind: :image,
        id: id,
        name: "picture.#{ext}",
        mime: mime,
        width: width,
        height: height,
        machine: nil
      }
    else
      _gone -> nil
    end
  end

  defp changed(author) do
    case Swarms.change(author) do
      %{files: files} ->
        Map.new(files, fn file ->
          {file.path,
           file
           |> Map.take([:path, :status, :added, :deleted])
           |> Map.merge(%{kind: :change, machine: nil})}
        end)

      nil ->
        %{}
    end
  end

  @doc "The column of a post for `shows`."
  @spec dump([t()]) :: map() | nil
  def dump([]), do: nil
  def dump(shows), do: %{"items" => shows}

  @doc "What `post` holds, as its page and its readers take it."
  @spec load(Post.t()) :: [t()]
  def load(%Post{shows: nil}), do: []

  def load(%Post{shows: shows}) do
    for item <- shows["items"] || shows[:items] do
      case Map.new(item, fn {key, value} -> {to_string(key), value} end) do
        %{"kind" => kind, "id" => id} = image when kind in ["image", :image] ->
          %{
            kind: :image,
            id: id,
            name: image["name"],
            mime: image["mime"],
            width: image["width"],
            height: image["height"],
            machine: image["machine"]
          }

        %{"path" => path} = change ->
          %{
            kind: :change,
            path: path,
            status: String.to_existing_atom(to_string(change["status"])),
            added: change["added"],
            deleted: change["deleted"],
            machine: change["machine"]
          }
      end
    end
  end

  @statuses ~w(modified added deleted renamed copied untracked conflict)

  @doc """
  What a member on the linked machine `peer` put into its post, or [] when it is not that.
  Its own machine checked that it is the member's. The picture and the branch are there.
  """
  @spec received(term(), String.t()) :: [t()]
  def received(items, peer) when is_list(items) and length(items) <= @most do
    if Enum.all?(items, &received?/1),
      do: load(%Post{shows: %{"items" => Enum.map(items, &Map.put(&1, "machine", peer))}}),
      else: []
  end

  def received(_other, _peer), do: []

  defp received?(
         %{"kind" => "image", "id" => id, "name" => name, "mime" => "image/" <> _} = image
       ),
       do:
         is_binary(id) and is_binary(name) and count?(image["width"]) and count?(image["height"])

  defp received?(%{"kind" => "change", "path" => path, "status" => status} = change),
    do:
      is_binary(path) and status in @statuses and count?(change["added"]) and
        count?(change["deleted"])

  defp received?(_other), do: false

  defp count?(n), do: is_nil(n) or (is_integer(n) and n >= 0)

  @doc "The words that name one item in a line of text."
  @spec name(t()) :: String.t()
  def name(%{kind: :image, name: name}), do: name
  def name(%{kind: :change, path: path}), do: path
end
