defmodule Ontic.Fleet.Links do
  @moduledoc """
  The owner's changes to the machines this one is linked to
  (ontic.platform.peer_links): an entry in peers.json and the key files both
  machines hold for each other. `Ontic.Instances` reads the list and
  `OnticWeb.Peer.PeerAuth` the keys, each on every use, so a change needs no
  restart.

  The owner types one shared key on both machines. It is the operator key, and the
  two agent keys come from it, so the same key on both sides makes all three
  match. An agent key can't be turned back into the shared one.
  """

  alias Ontic.Fleet.{Manager, Peer}
  alias Ontic.{HostFiles, Instances}

  @name ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/
  @target ~r/\A[A-Za-z0-9_\[][^\s'"`$\\;&|<>()]*\z/
  @scopes [:operator, :agent_work, :agent_personal]
  @port 4849

  @typedoc "What the page's form holds. `:key` is blank to keep the one there is."
  @type link :: %{
          name: String.t(),
          enabled: boolean(),
          may_call_here: boolean(),
          may_write_here: boolean(),
          may_ask_here: boolean(),
          may_start_here: boolean(),
          spillover_here: boolean(),
          ssh_target: String.t(),
          remote_port: String.t(),
          ssh_key_path: String.t(),
          domains: [String.t()],
          key: String.t()
        }

  @doc """
  Links a machine, or changes the one named `old`, and reconnects. Fields the
  form does not have stay in its entry. Answers the words for each field that
  is wrong.
  """
  @spec save(String.t() | nil, link()) :: :ok | {:error, %{atom() => String.t()}}
  def save(old, link) do
    link = %{link | name: String.trim(link.name), ssh_target: String.trim(link.ssh_target)}

    with :ok <- check(old, link),
         :ok <- make_ssh_key(link),
         :ok <- write_entry(old, link),
         :ok <- move_keys(old, link.name),
         :ok <- write_keys(link.name, String.trim(link.key)) do
      Manager.check_now(link.name)
    else
      {:error, text} when is_binary(text) -> {:error, %{base: text}}
      {:error, errors} -> {:error, errors}
    end
  end

  @doc "Unlinks a machine: its entry and its keys go, and it can no longer call here."
  @spec remove(String.t()) :: :ok | {:error, String.t()}
  def remove(name) do
    with :ok <- each_key(name, &HostFiles.remove/1),
         :ok <-
           HostFiles.update_json(Instances.peers_path(), [], fn entries ->
             {:ok, Enum.reject(entries, &named?(&1, name))}
           end),
         do: Manager.check_now()
  end

  @doc "Takes back `remove/1`, from the copies it kept."
  @spec restore(String.t()) :: :ok | {:error, String.t()}
  def restore(name) do
    path = Instances.peers_path()

    with {:ok, before} <- HostFiles.read_json(HostFiles.backup(path), []),
         [entry | _] <- Enum.filter(before, &named?(&1, name)),
         :ok <-
           HostFiles.update_json(path, [], fn entries ->
             {:ok, Enum.reject(entries, &named?(&1, name)) ++ [entry]}
           end),
         :ok <- each_key(name, &HostFiles.restore/1) do
      Manager.check_now(name)
    else
      [] -> {:error, "Ontic no longer has a copy of this link. Link the machine again."}
      {:error, text} -> {:error, text}
    end
  end

  @doc """
  The command that lets this machine's SSH key open Ontic's port on the peer
  and nothing else, or nil without a key to name. Run here, it also makes ssh
  remember the peer.
  """
  @spec allow_command(map()) :: String.t() | nil
  def allow_command(%{ssh_target: target, ssh_key_path: path, remote_port: port})
      when is_binary(target) and is_binary(path) do
    with {:ok, public} <- File.read(Path.expand(path) <> ".pub"),
         [type, body | _comment] <- String.split(public),
         true <- "#{type}#{body}" =~ ~r/\A[A-Za-z0-9@.+\/=-]+\z/ do
      rule =
        ~s(restrict,port-forwarding,permitopen=\\"127.0.0.1:#{port}\\",command=\\"/usr/bin/false\\")

      ~s(ssh #{target} "echo '#{rule} #{type} #{body}' >> .ssh/authorized_keys")
    else
      _no_key -> nil
    end
  end

  def allow_command(_peer), do: nil

  defp check(old, link) do
    port = Integer.parse(link.remote_port)

    errors =
      [
        name: name_error(old, link.name),
        ssh_target:
          if(link.enabled and not (link.ssh_target =~ @target),
            do: "Enter its SSH address, such as me@#{example(link.name)}."
          ),
        remote_port:
          if(not match?({n, ""} when n in 1..65_535, port), do: "Enter a port from 1 to 65535."),
        domains: if(link.domains == [], do: "Pick at least one."),
        key: key_error(old || link.name, String.trim(link.key))
      ]
      |> Enum.reject(fn {_field, error} -> is_nil(error) end)

    if errors == [], do: :ok, else: {:error, Map.new(errors)}
  end

  defp name_error(old, name) do
    cond do
      not (name =~ @name) -> "Use lowercase letters, digits and single dashes."
      name == Instances.name() -> "This machine has that name."
      name != old and name in listed() -> "A machine with that name is linked already."
      true -> nil
    end
  end

  defp key_error(name, ""),
    do: if(not File.exists?(Peer.key_path(name)), do: "Make a key, or paste the other machine's.")

  defp key_error(_name, key), do: if(key =~ ~r/\s/, do: "A key has no spaces or line breaks.")

  defp example(name), do: if(name =~ @name, do: name, else: "machine")

  defp listed do
    case HostFiles.read_json(Instances.peers_path(), []) do
      {:ok, entries} -> for %{"name" => name} <- entries, do: name
      {:error, _reason} -> []
    end
  end

  defp write_entry(old, link) do
    HostFiles.update_json(Instances.peers_path(), [], fn entries ->
      case Enum.find_index(entries, &named?(&1, old || link.name)) do
        nil -> {:ok, entries ++ [entry(link)]}
        index -> {:ok, List.update_at(entries, index, &Map.merge(&1, entry(link)))}
      end
    end)
  end

  defp entry(link) do
    ssh =
      if link.ssh_target == "",
        do: %{},
        else: %{"ssh_target" => link.ssh_target, "ssh_key_path" => ssh_key_path(link)}

    Map.merge(ssh, %{
      "name" => link.name,
      "remote_port" => String.to_integer(link.remote_port),
      "allowed_domains" => link.domains,
      "enabled" => link.enabled,
      "may_call_here" => link.may_call_here,
      "may_write_here" => link.may_write_here,
      "may_ask_here" => link.may_ask_here,
      "may_start_here" => link.may_start_here,
      "spillover_here" => link.spillover_here
    })
  end

  defp named?(entry, name), do: is_map(entry) and entry["name"] == name

  defp ssh_key_path(link) do
    case String.trim(link.ssh_key_path) do
      "" -> Path.join(Ontic.Paths.home(), ".ssh/ontic-#{link.name}")
      path -> path
    end
  end

  # A link gets an SSH key of its own, so the peer can limit it to one port.
  defp make_ssh_key(%{enabled: true} = link) do
    path = link |> ssh_key_path() |> Path.expand()

    if File.exists?(path) do
      :ok
    else
      _ = File.mkdir_p(Path.dirname(path))
      args = ["-q", "-t", "ed25519", "-N", "", "-C", "ontic-#{link.name}", "-f", path]

      case System.cmd("ssh-keygen", args, stderr_to_stdout: true) do
        {_out, 0} -> :ok
        {out, _status} -> {:error, %{ssh_key_path: "ssh-keygen says: #{String.trim(out)}"}}
      end
    end
  rescue
    ErlangError -> {:error, %{ssh_key_path: "This machine has no ssh-keygen to make a key with."}}
  end

  defp make_ssh_key(_link), do: :ok

  defp move_keys(old, name) when old in [nil, name], do: :ok

  defp move_keys(old, name) do
    Enum.each(@scopes, &File.rename(Peer.key_path(old, &1), Peer.key_path(name, &1)))
  end

  defp write_keys(_name, ""), do: :ok

  defp write_keys(name, key) do
    Enum.reduce_while(@scopes, :ok, fn scope, :ok ->
      case HostFiles.write(Peer.key_path(name, scope), scoped(key, scope)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp scoped(key, :operator), do: key

  defp scoped(key, scope),
    do: :crypto.mac(:hmac, :sha256, key, "ontic #{scope}") |> Base.url_encode64(padding: false)

  defp each_key(name, action) do
    Enum.reduce_while(@scopes, :ok, fn scope, :ok ->
      case action.(Peer.key_path(name, scope)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc "The form for a new link, or for the one named `name`."
  @spec form(String.t() | nil) :: map()
  def form(nil),
    do: %{
      "name" => "",
      "enabled" => "true",
      "may_call_here" => "true",
      "agents" => ~w(write ask start),
      "spillover_here" => "false",
      "ssh_target" => "",
      "remote_port" => "#{@port}",
      "ssh_key_path" => "",
      "domains" => ["work", "personal"]
    }

  def form(name) do
    case Ontic.Fleet.Store.get(name) do
      nil ->
        form(nil)

      peer ->
        %{
          "name" => peer.name,
          "enabled" => to_string(peer.enabled),
          "may_call_here" => to_string(peer[:may_call_here] != false),
          "agents" =>
            for(
              {act, flag} <- [
                {"write", :may_write_here},
                {"ask", :may_ask_here},
                {"start", :may_start_here}
              ],
              peer[flag] != false,
              do: act
            ),
          "spillover_here" => to_string(peer[:spillover_here] == true),
          "ssh_target" => peer.ssh_target || "",
          "remote_port" => to_string(peer.remote_port),
          "ssh_key_path" => peer.ssh_key_path || "",
          "domains" => Enum.map(peer.allowed_domains, &to_string/1)
        }
    end
  end
end
