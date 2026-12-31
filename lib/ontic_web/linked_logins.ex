defmodule OnticWeb.LinkedLogins do
  @moduledoc """
  The logins of other services on linked machines (ontic.web.shell.req.linked_logins): which there
  are and whether each is on, a tap on its switch, and what there is to choose from in one.

  `OnticWeb.Peer.EventsController` answers with `answer/1`, `turn/2` and `choices/2`, in the domains
  the link serves. `read/1`, `turn/3` and `choices/1` ask it from the other side.

  This is for the owner's page alone. No snapshot and no tool of an agent holds any of it.
  """
  alias Ontic.{Events, Instances}
  alias Ontic.Events.{Filter, Linked, Source}
  alias Ontic.Fleet.{Remote, Shown, Store}
  alias OnticWeb.LinkedAsk

  @path "/peer/v1/operator/event_logins"
  @choices "/peer/v1/operator/event_choices"
  @what "logins"
  @domains %{"work" => :work, "personal" => :personal}

  @typedoc "One of `Ontic.Events.services/1`. `direct` is nil where there are no direct messages."
  @type login :: %{
          workspace: String.t() | nil,
          login: String.t(),
          domain: :work | :personal,
          on: boolean(),
          error: String.t() | nil,
          note: String.t() | nil,
          direct: boolean() | nil
        }

  @typedoc "One of `Ontic.Events.told_here/0` there. `on` says whether its agents get text from outside."
  @type told :: %{
          id: String.t(),
          provider: String.t(),
          workspace: String.t(),
          login: String.t(),
          domain: :work | :personal,
          on: boolean()
        }

  ## The machine that answers

  @doc """
  The logins here of the `domains` a link serves, by service. A service without one of them is
  told only over a link for both domains, or when it cannot be asked at all. `told` are the logins
  whose agents here may get text from outside authors.
  """
  @spec answer([:work | :personal]) :: map()
  def answer(domains) do
    domains = Enum.uniq(domains)

    direct =
      for s <- Events.connected(), Events.direct?(s), into: %{}, do: {s.id, s.include_direct}

    %{
      "services" =>
        for %{logins: logins, missing: missing} = service <- Events.services(domains),
            logins != [] or missing != nil or length(domains) == 2 do
          %{
            "provider" => service.provider,
            "missing" => missing_json(missing),
            "logins" => Enum.map(logins, &login_json(&1, direct))
          }
        end,
      "told" =>
        for source <- Events.told_here(), source.domain in domains do
          source
          |> Map.take([:id, :provider, :workspace, :login, :domain])
          |> Map.put(:on, source.outside_text)
        end
    }
  end

  defp missing_json({kind, words}), do: %{"kind" => kind, "words" => words}
  defp missing_json(nil), do: nil

  defp login_json(login, direct) do
    login
    |> Map.take([:workspace, :login, :domain, :error, :note])
    |> Map.merge(%{on: login.source_id != nil, direct: direct[login.source_id]})
  end

  @doc """
  Turns the login that `params` name `on` or off, or its `direct` messages, for a link that serves
  `domains`. With `outside_text` they name one of `told` by its `id`.
  """
  @spec turn(map(), [:work | :personal]) :: :ok | {:error, String.t()}
  def turn(%{"outside_text" => tell?, "id" => id}, domains) when is_boolean(tell?) do
    if Enum.any?(Events.told_here(), &(&1.id == id and &1.domain in domains)),
      do: Events.tell_outside_text(id, tell?),
      else: gone()
  end

  def turn(%{"direct" => include?} = params, domains) when is_boolean(include?) do
    source = connected(params, domains)

    cond do
      source == nil -> gone()
      Events.direct?(source) -> Events.include_direct(source.id, include?)
      true -> {:error, "That login has no direct messages."}
    end
  end

  def turn(%{"on" => true} = params, domains) do
    found =
      for %{provider: provider, logins: logins} <- Events.services(domains),
          %{workspace: "" <> _} = login <- logins,
          named?(params, provider, login),
          do: {provider, login}

    case found do
      [{provider, login} | _] ->
        {:ok, _source} = Events.connect(provider, login, login.domain)
        :ok

      [] ->
        gone()
    end
  end

  def turn(%{"on" => false} = params, domains) do
    case connected(params, domains) do
      nil -> gone()
      source -> Events.disconnect(source.id)
    end
  end

  def turn(_params, _domains), do: {:error, "Name a login, and whether it is to be on."}

  @doc "What there is to choose from in the login that `params` name (`Ontic.Events.choices/1`)."
  @spec choices(map(), [:work | :personal]) :: {:ok, map()} | {:error, String.t()}
  def choices(params, domains) do
    case connected(params, domains) do
      nil -> gone()
      source -> {:ok, Events.choices(source)}
    end
  end

  defp gone, do: {:error, "#{Instances.name()} does not have that login any more."}

  defp connected(params, domains) do
    Enum.find(Events.connected(), &(&1.domain in domains and named?(params, &1.provider, &1)))
  end

  defp named?(params, provider, login) do
    {params["provider"], params["workspace"], params["login"], params["domain"]} ==
      {provider, login.workspace, login.login, to_string(login.domain)}
  end

  ## The machine that asks

  @doc """
  Every linked machine, with nil when it can be asked now, else why its `what` are missing here.
  """
  @spec machines(String.t()) :: [{String.t(), String.t() | nil}]
  def machines(what \\ @what), do: LinkedAsk.machines("event_logins", what, what)

  @doc "Whether the machine `name` lets this one turn direct messages of a login on and off."
  @spec turns_direct?(String.t()) :: boolean()
  def turns_direct?(name), do: Remote.can?(Store.get(name), "event_direct")

  @doc """
  The services of the machine `name` with their logins, and its `told`, nil from an older Ontic. Or
  why there are none.
  """
  @spec read(String.t()) ::
          {:ok, %{services: [map()], told: [told()] | nil}} | {:error, String.t()}
  def read(name) do
    with %{allowed_domains: domains} <- Shown.get(name),
         {:ok, body} <- LinkedAsk.get(name, @path, [], wait: :long) do
      services =
        for %{"provider" => "" <> _ = provider} = json <- List.wrap(body["services"]) do
          %{
            provider: provider,
            missing: missing(json["missing"]),
            logins: Enum.flat_map(List.wrap(json["logins"]), &login(&1, domains))
          }
        end

      {:ok, %{services: services, told: told(body["told"], domains)}}
    else
      nil -> {:error, LinkedAsk.away(name, @what)}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, @what)}
    end
  end

  defp told(rows, domains) when is_list(rows) do
    for %{"id" => "" <> _ = id, "domain" => domain, "on" => on?} = json <- rows,
        is_boolean(on?) and @domains[domain] in domains,
        ["" <> _ = provider, "" <> _ = workspace, "" <> _ = login] <-
          [Enum.map(~w(provider workspace login), &json[&1])] do
      %{
        id: id,
        provider: provider,
        workspace: workspace,
        login: login,
        domain: @domains[domain],
        on: on?
      }
    end
  end

  defp told(_older, _domains), do: nil

  defp missing(%{"kind" => "failing", "words" => "" <> _ = words}), do: {:failing, words}
  defp missing(%{"words" => "" <> _ = words}), do: {:absent, words}
  defp missing(_none), do: nil

  defp login(%{"login" => "" <> _ = login, "domain" => domain, "on" => on?} = json, domains)
       when is_boolean(on?) do
    if @domains[domain] in domains do
      [
        %{
          workspace: text(json["workspace"]),
          login: login,
          domain: @domains[domain],
          on: on?,
          error: text(json["error"]),
          note: text(json["note"]),
          direct: if(is_boolean(json["direct"]), do: json["direct"])
        }
      ]
    else
      []
    end
  end

  defp login(_not_whole, _domains), do: []

  @doc """
  Sends the owner's tap on a switch of `login` of the machine `name` there: `what` is `:on` for the
  login and `:direct` for its direct messages. It is never sent twice.
  """
  @spec turn(String.t(), String.t(), login(), :on | :direct, boolean()) ::
          :ok | {:error, String.t()}
  def turn(name, provider, login, what, on?),
    do: send_tap(name, provider |> named(login) |> Map.put(what, on?))

  @doc "Sends the owner's tap on text from outside authors of the `told` login `id` of `name` there."
  @spec tell_outside_text(String.t(), String.t(), boolean()) :: :ok | {:error, String.t()}
  def tell_outside_text(name, id, tell?), do: send_tap(name, %{id: id, outside_text: tell?})

  defp send_tap(name, body) do
    case LinkedAsk.post(name, @path, body, wait: :long) do
      {:ok, _done} -> :ok
      {:error, why} -> {:error, LinkedAsk.undone(name, why)}
    end
  end

  @doc """
  What there is to choose from in `source`, one of this machine or of a linked one, which is asked.
  `unlisted` says why a linked one's names are missing.
  """
  @spec choices(Source.t()) :: map()
  def choices(%Source{machine: machine} = source) do
    here = source |> Events.choices() |> Map.put(:unlisted, nil)

    cond do
      machine == "" ->
        here

      # The login of a subscription there can be one of this machine.
      machine == Instances.name() ->
        source = %{source | login: Linked.login(source)}
        own = connected(Map.new(named(source.provider, source), &text_key/1), [source.domain])
        if own, do: choices(own), else: here

      true ->
        asked(machine, source, here)
    end
  end

  defp text_key({key, value}), do: {to_string(key), to_string(value)}

  defp asked(name, source, here) do
    login = %{source | login: Linked.login(source)}

    with nil <- Map.get(Map.new(machines("names")), name, LinkedAsk.away(name, "names")),
         {:ok, body} <-
           LinkedAsk.get(name, @choices, Enum.to_list(named(source.provider, login)), wait: :long) do
      known(body, here)
    else
      {:error, why} -> %{here | unlisted: LinkedAsk.unread(name, why, "names")}
      why -> %{here | unlisted: why}
    end
  end

  # What a newer Ontic adds stays out.
  defp known(body, here) do
    %{
      here
      | fields: for(field <- texts(body["fields"]), field in Filter.fields(), do: field),
        kinds: texts(body["kinds"]),
        asked_kinds:
          for({kind, "" <> _ = words} <- body["asked_kinds"] || %{}, into: %{}, do: {kind, words}),
        resources: texts(body["resources"]),
        direct?: body["direct?"] == true,
        places_help: text(body["places_help"]) || here.places_help,
        left_out: text(body["left_out"])
    }
  end

  defp named(provider, login),
    do: %{
      provider: provider,
      workspace: login.workspace,
      login: login.login,
      domain: login.domain
    }

  defp texts(list), do: for("" <> _ = text <- List.wrap(list), do: text)

  defp text("" <> _ = text) when text != "", do: text
  defp text(_none), do: nil
end
