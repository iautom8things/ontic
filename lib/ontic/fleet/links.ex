defmodule Ontic.Fleet.Links do
  @moduledoc """
  The owner's changes to the machines this one is linked to
  (ontic.platform.peer_links): an entry in peers.json and the key files both
  machines hold for each other. `Ontic.Instances` reads the list and
  `OnticWeb.Peer.PeerAuth` the keys, each on every use, so a change needs no
  restart.

  The owner types one shared key on both machines. It is the operator key, and an
  agent key for each domain comes from it, so the same key on both sides makes them
  match. An agent key can't be turned back into the shared one.

  A link holds agent keys only for the domains the machine may see. The shared key can
  make the other one on that machine, so what keeps it out here is that this machine
  has no such file to compare with.
  """

  alias Ontic.Agents.Presence
  alias Ontic.Fleet.{Manager, Peer}
  alias Ontic.{HostFiles, Instances}
  alias Ontic.Safety.Switches

  @name ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/
  @target ~r/\A[A-Za-z0-9_\[][^\s'"`$\\;&|<>()]*\z/
  @scopes [:operator, :agent_work, :agent_personal]
  @agent_scopes %{"work" => :agent_work, "personal" => :agent_personal}
  @port 4849
  # What the agents of a linked machine may do here: the word of the form and the field of the entry.
  @acts [{"write", "may_write_here"}, {"ask", "may_ask_here"}, {"start", "may_start_here"}]
  @rights ["may_call_here" | Enum.map(@acts, &elem(&1, 1))]
  # A no to each right of a link, written out, since a missing one can count as a yes.
  @nothing (@rights ++ ~w(spillover_here whole_machine may_terminal_here))
           |> Map.new(&{&1, false})
           |> Map.put("terminals_off", true)

  @typedoc """
  What the page's form holds. `:key` is blank to keep the one there is. Without
  `:may_terminal_here` or `:accepts_offload` the entry keeps what it says of that. With nil for
  `:may_terminal_here` it says nothing (`Ontic.Instances.may_terminal_here?/1`).
  """
  @type link :: %{
          required(:name) => String.t(),
          required(:enabled) => boolean(),
          required(:may_call_here) => boolean(),
          required(:may_write_here) => boolean(),
          required(:may_ask_here) => boolean(),
          required(:may_start_here) => boolean(),
          required(:spillover_here) => boolean(),
          required(:whole_machine) => boolean(),
          optional(:may_terminal_here) => boolean() | nil,
          optional(:accepts_offload) => boolean(),
          required(:shared_projects) => String.t(),
          required(:ssh_target) => String.t(),
          required(:remote_port) => String.t(),
          required(:ssh_key_path) => String.t(),
          required(:domains) => [String.t()],
          required(:key) => String.t()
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
         added = added(old, link),
         :ok <- make_ssh_key(link),
         :ok <- write_entry(old, link),
         :ok <- move_keys(old, link.name),
         :ok <- drop_keys(old || link.name, @scopes -- scopes(link.domains)),
         :ok <- drop_keys(link.name, @scopes -- scopes(link.domains)),
         :ok <- write_keys(link, String.trim(link.key), added) do
      # A stream that is open there asks again what its link may see.
      Phoenix.PubSub.broadcast(Ontic.PubSub, Presence.topic(), {:thread_changed, :lead})
      Manager.check_now(link.name)
    else
      {:error, text} when is_binary(text) -> {:error, %{base: text}}
      {:error, errors} -> {:error, errors}
    end
  end

  @doc """
  Changes what the entry of `name` says of terminals here, and reconnects. It is the same as a
  save of the form with that box alone: false is the owner's off, and nil takes their word away.
  """
  @spec set_terminals(String.t(), boolean() | nil) :: :ok | {:error, String.t()}
  def set_terminals(name, on?) do
    box = terminals(%{may_terminal_here: on?})

    with :ok <-
           HostFiles.update_json(Instances.peers_path(), [], fn entries ->
             {:ok, Enum.map(entries, &if(named?(&1, name), do: change(&1, box), else: &1))}
           end),
         do: Manager.check_now(name)
  end

  @doc """
  Switches the link to `name` off both ways in its entry, which stays: this machine does not
  connect, and that one and its agents may do nothing here. The entry keeps what they could do as
  `before_off`, for `had/1`. `reconnect/1` makes it count.
  """
  @spec switch_off(String.t()) :: :ok | {:error, String.t()}
  def switch_off(name) do
    HostFiles.update_json(Instances.peers_path(), [], fn entries ->
      {:ok, Enum.map(entries, &if(named?(&1, name), do: off(&1), else: &1))}
    end)
  end

  defp off(entry) do
    had = if not on_entry?(entry), do: entry["before_off"]

    entry
    |> Map.merge(Map.new(@rights, &{&1, false}))
    |> Map.merge(%{"enabled" => false, "before_off" => had || rights(entry)})
  end

  # One that is missing is as `may_call_here`, which is true when missing itself.
  defp rights(entry) do
    call? = Map.get(entry, "may_call_here", true)
    Map.new(@rights, &{&1, Map.get(entry, &1, call?)})
  end

  @doc """
  What the machine `name` could do here before `switch_off/1`, as the fields of `form/1`, or nil
  for a link that was not switched off so.
  """
  @spec had(String.t()) :: map() | nil
  def had(name) do
    case entry_of(name) do
      %{"before_off" => %{} = had} ->
        acts = for {act, flag} <- @acts, had[flag] == true, do: act
        %{"may_call_here" => to_string(had["may_call_here"] == true), "agents" => acts}

      _not_off ->
        nil
    end
  end

  @typedoc "What an entry says of the rights here and of those it had before it was switched off."
  @type said :: %{String.t() => term()}

  @doc "What each link says of rights here, by its name, for `take_back/2`."
  @spec said() :: {:ok, %{String.t() => said()}} | {:error, String.t()}
  def said do
    with {:ok, entries} <- HostFiles.read_json(Instances.peers_path(), []) do
      # Of two with one name the first counts, as in `Ontic.Instances.parse_peers/2`.
      {:ok,
       for(%{"name" => name} = entry <- Enum.reverse(entries), into: %{}, do: {name, said(entry)})}
    end
  end

  defp said(entry), do: Map.take(entry, ["before_off" | Map.keys(@nothing)])

  @doc "Whether a link with `said` has a no written for every right, and keeps none for later."
  @spec nothing?(said()) :: boolean()
  def nothing?(said), do: said == @nothing

  @doc """
  Writes a no for every right of the link `name`, also those it had before it was switched off, and
  closes what it has open here. Its domains, what it gets of shared projects and the way from here
  to there stay. An entry that does not say `said` any more stays as it is: `{:error, :changed}`.
  """
  @spec take_back(String.t(), said()) :: :ok | {:error, :changed | String.t()}
  def take_back(name, said) do
    take = fn entries ->
      case Enum.find(entries, &named?(&1, name)) do
        %{} = entry ->
          if said(entry) == said,
            do: {:ok, Enum.map(entries, &if(named?(&1, name), do: nothing(&1), else: &1))},
            else: {:error, :changed}

        nil ->
          {:error, :changed}
      end
    end

    with :ok <- HostFiles.update_json(Instances.peers_path(), [], take),
         do: Manager.check_now(name)
  end

  defp nothing(entry), do: entry |> Map.merge(@nothing) |> Map.delete("before_off")

  @doc """
  The machines with a key here and no entry. Such a key still opens this machine
  (`Ontic.Instances.may_call_here?/1`). None while the list cannot be read.
  """
  @spec strays() :: [String.t()]
  def strays do
    with {:ok, said} <- said(),
         {:ok, files} <- "any" |> Peer.key_path() |> Path.dirname() |> File.ls() do
      names =
        for file <- files,
            [_file, name] <- [Regex.run(~r/\A([a-z0-9-]+)(?:\.agent_\w+)?\.key\z/, file)],
            not is_map_key(said, name),
            do: name

      names |> Enum.uniq() |> Enum.sort()
    else
      _unread_or_no_keys -> []
    end
  end

  @doc "Puts away the keys of one of `strays/0`. One that is linked by now keeps them."
  @spec put_away(String.t()) :: :ok | {:error, :changed | String.t()}
  def put_away(name), do: if(name in strays(), do: remove(name), else: {:error, :changed})

  @doc """
  Whether the entry of `name` is there and on, as the file says now. A machine that only connects
  to this one is on while it may.
  """
  @spec on?(String.t()) :: boolean()
  def on?(name) do
    case entry_of(name) do
      %{} = entry -> on_entry?(entry)
      nil -> false
    end
  end

  defp on_entry?(%{"enabled" => false} = entry),
    do: entry["they_connect"] == true and entry["may_call_here"] != false

  defp on_entry?(_entry), do: true

  defp entry_of(name) do
    case HostFiles.read_json(Instances.peers_path(), []) do
      {:ok, entries} -> Enum.find(entries, &named?(&1, name))
      {:error, _reason} -> nil
    end
  end

  @doc "Goes by what the entry of `name` says now."
  @spec reconnect(String.t()) :: :ok
  def reconnect(name), do: Manager.check_now(name)

  @doc "Unlinks a machine: its entry and its keys go, and it can no longer call here."
  @spec remove(String.t()) :: :ok | {:error, String.t()}
  def remove(name) do
    with :ok <- each_key(name, @scopes, &HostFiles.remove/1),
         :ok <-
           HostFiles.update_json(Instances.peers_path(), [], fn entries ->
             {:ok, Enum.reject(entries, &named?(&1, name))}
           end),
         # Its own process alone stops. The other machines keep their connections.
         do: Manager.check_now(name)
  end

  @doc "The domains of the link `name` that `remove/1` took away, or nil when there is none to restore."
  @spec removed(String.t()) :: [String.t()] | nil
  def removed(name) do
    with false <- name in listed(),
         {:ok, before} <- HostFiles.read_json(HostFiles.backup(Instances.peers_path()), []),
         %{} = entry <- Enum.find(before, &named?(&1, name)) do
      List.wrap(entry["allowed_domains"])
    else
      _none -> nil
    end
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
         :ok <- each_key(name, scopes(entry["allowed_domains"]), &HostFiles.restore/1) do
      Manager.check_now(name)
    else
      [] -> {:error, "Ontic no longer has a copy of this link. Link the machine again."}
      {:error, text} -> {:error, text}
    end
  end

  @doc """
  The command that lets this machine's SSH key open Ontic's port on the peer
  and nothing else, or nil without a key to name. `port-forwarding` allows forwards both ways, so
  `permitlisten` names one port that no account but root can listen on. Run here, it also makes
  ssh remember the peer.
  """
  @spec allow_command(map()) :: String.t() | nil
  def allow_command(%{ssh_target: target, ssh_key_path: path, remote_port: port})
      when is_binary(target) and is_binary(path) do
    with {:ok, public} <- File.read(Path.expand(path) <> ".pub"),
         [type, body | _comment] <- String.split(public),
         true <- "#{type}#{body}" =~ ~r/\A[A-Za-z0-9@.+\/=-]+\z/ do
      rule =
        ~s(restrict,port-forwarding,permitopen=\\"127.0.0.1:#{port}\\",) <>
          ~s(permitlisten=\\"127.0.0.1:1\\",command=\\"/usr/bin/false\\")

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
        nil -> {:ok, entries ++ [change(%{}, entry(link))]}
        index -> {:ok, List.update_at(entries, index, &change(&1, entry(link)))}
      end
    end)
  end

  # A nil takes the field out of the entry.
  defp change(before, entry),
    do: before |> Map.merge(entry) |> Map.reject(fn {_field, value} -> value == nil end)

  # An older Ontic reads the false, and this one the mark (`Ontic.Instances.may_terminal_here?/1`).
  defp terminals(%{may_terminal_here: false}),
    do: %{"may_terminal_here" => false, "terminals_off" => true}

  defp terminals(%{may_terminal_here: yes_or_nil}),
    do: %{"may_terminal_here" => yes_or_nil, "terminals_off" => nil}

  defp terminals(_not_shown), do: %{}

  defp entry(link) do
    ssh =
      if link.ssh_target == "",
        do: %{},
        else: %{"ssh_target" => link.ssh_target, "ssh_key_path" => ssh_key_path(link)}

    copies = for {:accepts_offload, on?} <- link, into: %{}, do: {"accepts_offload", on?}
    # What it could do before it was switched off counts until the link is on again either way.
    had = if link.enabled or link.may_call_here, do: %{"before_off" => nil}, else: %{}

    ssh
    |> Map.merge(copies)
    |> Map.merge(had)
    |> Map.merge(terminals(link))
    |> Map.merge(%{
      "name" => link.name,
      "remote_port" => String.to_integer(link.remote_port),
      "allowed_domains" => link.domains,
      "enabled" => link.enabled,
      "may_call_here" => link.may_call_here,
      "may_write_here" => link.may_write_here,
      "may_ask_here" => link.may_ask_here,
      "may_start_here" => link.may_start_here,
      "spillover_here" => link.spillover_here,
      "whole_machine" => link.whole_machine,
      "shared_projects" => link.shared_projects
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

  defp scopes(domains),
    do: [:operator | for(d <- List.wrap(domains), scope = @agent_scopes[d], do: scope)]

  # The domains this change ticks on a link that is there already.
  defp added(old, link) do
    with {:ok, entries} <- HostFiles.read_json(Instances.peers_path(), []),
         %{"allowed_domains" => before} when is_list(before) <-
           Enum.find(entries, &named?(&1, old || link.name)) do
      link.domains -- before
    else
      _new_or_unread -> []
    end
  end

  # Without a new shared key only a domain that was just ticked gets its key, made from
  # the shared one that is here. One that is missing for another reason stays missing.
  defp write_keys(link, "", added) do
    with [_ | _] <- added, {:ok, key} <- File.read(Peer.key_path(link.name)) do
      write_scoped(link.name, String.trim(key), scopes(added) -- [:operator])
    else
      _nothing_to_make -> :ok
    end
  end

  defp write_keys(link, key, _added), do: write_scoped(link.name, key, scopes(link.domains))

  defp write_scoped(name, key, scopes),
    do: each_key(name, scopes, &HostFiles.write(&1, scoped(key, &2)))

  # For good, the copy of an earlier one too.
  defp drop_keys(name, scopes) do
    each_key(name, scopes, fn path ->
      Enum.find_value([path, HostFiles.backup(path)], :ok, fn file ->
        case File.rm(file) do
          {:error, reason} when reason != :enoent ->
            {:error, "#{file} could not be removed (#{:file.format_error(reason)})."}

          _gone ->
            nil
        end
      end)
    end)
  end

  defp scoped(key, :operator), do: key

  defp scoped(key, scope),
    do: :crypto.mac(:hmac, :sha256, key, "ontic #{scope}") |> Base.url_encode64(padding: false)

  defp each_key(name, scopes, action) do
    Enum.reduce_while(scopes, :ok, fn scope, :ok ->
      path = Peer.key_path(name, scope)

      case if(is_function(action, 2), do: action.(path, scope), else: action.(path)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  The form for a new link, or for the one named `name`. `may_terminal_here` is empty until the
  owner has said yes or no to it. While new links start with no right (`Ontic.Safety.Switches`),
  the one for a new link has nothing ticked that the other machine may do or see here.
  """
  @spec form(String.t() | nil) :: map()
  def form(nil), do: if(Switches.on?(:new_links), do: new(), else: Map.merge(new(), no_right()))

  def form(name) do
    case Ontic.Fleet.Store.get(name) do
      nil ->
        form(nil)

      peer ->
        %{
          "name" => peer.name,
          "enabled" => to_string(Ontic.Fleet.Store.set_on?(name)),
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
          "whole_machine" => to_string(peer[:whole_machine] == true),
          "may_terminal_here" => to_string(peer[:may_terminal_here]),
          "accepts_offload" => to_string(peer[:accepts_offload] == true),
          "shared_projects" => to_string(peer[:shared_projects] || :messages),
          "ssh_target" => peer.ssh_target || "",
          "remote_port" => to_string(peer.remote_port),
          "ssh_key_path" => peer.ssh_key_path || "",
          "domains" => Enum.map(peer.allowed_domains, &to_string/1)
        }
    end
  end

  defp new,
    do: %{
      "name" => "",
      "enabled" => "true",
      "may_call_here" => "true",
      "agents" => ~w(write ask start),
      "spillover_here" => "false",
      "whole_machine" => "true",
      "may_terminal_here" => "",
      "accepts_offload" => "false",
      "shared_projects" => "messages",
      "ssh_target" => "",
      "remote_port" => "#{@port}",
      "ssh_key_path" => "",
      "domains" => ["work", "personal"]
    }

  defp no_right,
    do: %{
      "may_call_here" => "false",
      "agents" => [],
      "whole_machine" => "false",
      "may_terminal_here" => "false",
      "domains" => []
    }
end
