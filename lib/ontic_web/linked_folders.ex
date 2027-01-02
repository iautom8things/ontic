defmodule OnticWeb.LinkedFolders do
  @moduledoc """
  The folders of a linked machine, for the owner who picks one for a project there
  (ontic.web.project.req.linked_folders).

  `OnticWeb.Peer.FolderController` answers with `answer/2` and `make/2`, in the domains the link serves.
  `read/3` and `create/4` ask from the other side and give what `Ontic.Repos.Browser` gives here.
  """
  alias Ontic.Fleet.{Protocol, Reach, Store}
  alias Ontic.Repos.Browser
  alias OnticWeb.LinkedAsk
  alias OnticWeb.Peer.Scope

  @path "/peer/v1/operator/folders"
  @what "folders"
  @flags [
    git?: "git",
    bw?: "bw",
    spec?: "spec",
    already_in_ontic?: "in_ontic",
    way_only?: "way_only"
  ]
  @texts [branch: "branch", remote: "remote"]

  ## The machine that answers

  @doc "The folder that `params` name, for a link that serves `domains`."
  @spec answer(map(), [Browser.domain()]) :: map()
  def answer(params, domains) do
    opts = [show_hidden: params["hidden"] == "true", domains: seen(domains)]

    case Browser.list(params["path"], opts) do
      {:ok, listing} ->
        %{
          "folder" => json(listing.folder),
          "crumbs" => listing.crumbs,
          "places" => listing.places,
          "entries" => Enum.map(listing.entries, &json/1),
          "cut" => listing.cut?,
          "note" => listing.note
        }

      {:error, why} ->
        %{"refused" => why}
    end
  end

  @doc "Makes the folder that `params` name."
  @spec make(map(), [Browser.domain()]) :: map()
  def make(params, domains) do
    opts = [git: params["git"], bw: params["bw"], domains: seen(domains)]

    case Browser.create_folder(params["parent"] || "", params["name"], opts) do
      {:ok, entry, note} -> %{"folder" => json(entry), "note" => note}
      {:error, why} -> %{"refused" => why}
    end
  end

  defp seen(domains), do: if(Scope.sees_all?(domains), do: :all, else: domains)

  defp json(entry) do
    for {field, key} <- @flags ++ @texts,
        into: %{
          "name" => entry.name,
          "path" => entry.path,
          "display_path" => entry.display_path,
          "domain" => entry.domain
        },
        do: {key, Map.fetch!(entry, field)}
  end

  ## The machine the owner looks from

  @doc "The folder `path` of the machine `name`, as `Ontic.Repos.Browser.list/2`. Option `:show_hidden`."
  @spec read(String.t(), String.t() | nil, keyword()) ::
          {:ok, Browser.listing()} | {:error, String.t()}
  def read(name, path, opts \\ []) do
    params = [path: path || "", hidden: opts[:show_hidden] == true]

    with :ok <- new_enough(name),
         {:ok, %{"folder" => folder, "entries" => entries} = json} when is_list(entries) <-
           LinkedAsk.get(name, @path, params, wait: :long),
         %{} = folder <- entry(folder) do
      {:ok,
       %{
         folder: folder,
         crumbs: crumbs(json["crumbs"]),
         places: crumbs(json["places"]),
         entries: for(json <- entries, entry = entry(json), do: entry),
         cut?: json["cut"] == true,
         note: if(is_binary(json["note"]), do: json["note"])
       }}
    else
      {:error, {:older, why}} -> {:error, why}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, @what)}
      other -> refused(other)
    end
  end

  @doc "Has the machine `name` make a folder, as `Ontic.Repos.Browser.create_folder/3`. It is asked once."
  @spec create(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Browser.entry(), String.t() | nil} | {:error, String.t()}
  def create(name, parent, folder, opts \\ []) do
    body = %{parent: parent, name: folder, git: opts[:git] == true, bw: opts[:bw] == true}

    with :ok <- takes_acts(name),
         :ok <- new_enough(name),
         {:ok, %{"folder" => made} = json} <- LinkedAsk.post(name, @path, body, wait: :long),
         %{} = entry <- entry(made) do
      {:ok, entry, if(is_binary(json["note"]), do: json["note"])}
    else
      {:error, {:older, why}} -> {:error, why}
      {:error, :late} -> {:error, "#{name} did not answer. Look there before you try again."}
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
      other -> refused(other)
    end
  end

  defp takes_acts(name),
    do: if(Store.reads_only?(name), do: {:error, {:older, Reach.no_acts(name, "")}}, else: :ok)

  # One whose snapshot has not come yet is asked, and says itself what is wrong.
  defp new_enough(name) do
    case Store.get(name) do
      %{snapshot: %{}} = peer ->
        if Protocol.knows?(peer, :folders),
          do: :ok,
          else: {:error, {:older, LinkedAsk.older(name, @what)}}

      _unknown ->
        :ok
    end
  end

  defp refused({:ok, %{"refused" => "" <> _ = why}}), do: {:error, why}
  defp refused(_unknown), do: {:error, "It answered in a way Ontic could not read."}

  defp entry(%{"name" => "" <> _ = name, "path" => "" <> _ = path} = json) do
    flags = for {field, key} <- @flags, do: {field, json[key] == true}
    texts = for {field, key} <- @texts, do: {field, if(is_binary(json[key]), do: json[key])}
    shown = if is_binary(json["display_path"]), do: json["display_path"], else: path

    Map.new([name: name, path: path, display_path: shown, domain: domain(json)] ++ flags ++ texts)
  end

  defp entry(_unknown), do: nil

  defp domain(%{"domain" => "work"}), do: :work
  defp domain(%{"domain" => "personal"}), do: :personal
  defp domain(_none), do: nil

  defp crumbs(list) do
    for %{"name" => "" <> _ = name, "path" => "" <> _ = path} <- List.wrap(list),
        do: %{name: name, path: path}
  end
end
