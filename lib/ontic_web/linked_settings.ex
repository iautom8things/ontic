defmodule OnticWeb.LinkedSettings do
  @moduledoc """
  The settings of a linked machine, to see and change (ontic.web.shell.req.linked_settings).

  `OnticWeb.Peer.SettingsController` answers with `answer/0` and `run/1`, only over a link that
  sees all of that machine. `read/1` and `change/2` ask it from the other side, for the owner's
  page alone: no tool of an agent holds any of this.

  Each part has a `seen`, a digest of its value. A change names the one the page showed and is
  refused when the value is another by then. The change goes the way of the machine's own page, so
  it stands in its history as the owner's. Whether a login is work or personal changes only over a
  link with both domains.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{
    Domains,
    HostCatalog,
    House,
    ImageGen,
    Instances,
    Logins,
    Repo,
    Settings,
    StartModels
  }

  alias Ontic.Cards.Model
  alias Ontic.Domains.AccountMarks
  alias Ontic.Fleet.Store
  alias Ontic.Instances.Harnesses
  alias Ontic.Ops.Capacity.Weight
  alias Ontic.Sessions.Session
  alias Ontic.Settings.Schema
  alias Ontic.Watches.Governance

  alias OnticWeb.{
    InstancesComponents,
    JobModels,
    LinkedAsk,
    LinkedGithub,
    LinkedReach,
    LinkedServers
  }

  alias OnticWeb.Live.Shell

  @path "/peer/v1/operator/settings"
  @harnesses [:claude, :codex, :antigravity, :grok]
  @domains [:work, :personal]
  @weights Enum.map(Weight.all(), &Atom.to_string/1)
  @stale "That changed since. Look at it again."

  @type login :: %{
          harness: atom(),
          profile: String.t(),
          account: String.t() | nil,
          domain: :work | :personal,
          on?: boolean(),
          note: String.t() | nil,
          signed_in?: boolean() | nil,
          running: non_neg_integer(),
          seen: String.t()
        }
  @type choice :: %{
          harness: atom(),
          profile: String.t(),
          account: String.t() | nil,
          domain: :work | :personal,
          models: [%{id: String.t(), label: String.t(), efforts: [String.t()]}]
        }
  @type t :: %{
          limits: %{values: %{String.t() => integer()}, seen: String.t()},
          wakes_today: non_neg_integer(),
          programs: [%{harness: atom(), on?: boolean(), installed?: boolean(), seen: String.t()}],
          logins: [login()],
          marks?: boolean() | nil,
          models: [JobModels.row()],
          images: map(),
          weight: %{weight: String.t(), seen: String.t()},
          reach: LinkedReach.t() | nil,
          servers: map() | nil,
          github: LinkedGithub.t() | nil
        }

  ## The machine that answers

  @doc """
  The settings of this machine, as JSON-ready maps, for the machine `asker` over a link with `only`
  one domain or, with nil, both.
  """
  @spec answer(Domains.domain() | nil, String.t() | nil) :: map()
  def answer(only \\ nil, asker \\ nil) do
    domains = Domains.snapshot(nil)
    {limits, _version} = Settings.limits()
    models = models(:small, domains, only)

    %{
      "limits" => seal(%{"values" => limits}),
      "wakes_today" => Governance.most_wakes_today(),
      "programs" => programs(),
      "logins" => logins(domains, only),
      "marks" => marks?(only),
      "model" => model(models),
      "models" => models,
      "start" => models(:start, domains, only),
      "ask" => models(:ask, domains, only),
      "images" => images(domains, only),
      "weight" => seal(%{"weight" => to_string(Weight.saved() || "automatic")}),
      "servers" => LinkedServers.answer(only),
      "github" => LinkedGithub.answer(only),
      "reach" => LinkedReach.answer(only, asker)
    }
  end

  defp seal(value, more \\ %{}), do: value |> Map.merge(more) |> Map.put("seen", digest(value))

  defp digest(value) do
    value
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  defp programs do
    for %{harness: harness} = state <- Harnesses.states() do
      seal(%{"harness" => harness, "on" => state.pick != :off}, %{
        "installed" => state.installed? != false
      })
    end
  end

  # A machine for work alone marks nothing as personal, as on its own page.
  defp marks?(only), do: only == nil and Instances.local_domains() != [:work]

  # A row for each account, as on the machine's own page. A link for one domain hears of no login of
  # the other one.
  defp logins(domains, only) do
    host = HostCatalog.snapshot()
    running = running()

    for harness <- @harnesses,
        %{here?: true} = row <- InstancesComponents.profile_card(harness, host, domains).rows,
        shown?(only, row) do
      seal(
        %{
          "harness" => harness,
          "profile" => row.name,
          "on" => not row.disabled,
          "note" => row.note,
          "domain" => row.domain || :work
        },
        %{
          "account" => row.account && row.account.name,
          "signed_in" => row.account && row.account.signed_in?,
          "running" =>
            {harness, row.name}
            |> Logins.same()
            |> Enum.map(&Map.get(running, &1, 0))
            |> Enum.sum()
        }
      )
    end
  end

  # How many sessions are open on each profile.
  defp running do
    Map.new(
      Repo.all(
        from s in Session,
          where: s.status != :ended,
          group_by: [s.harness, s.profile],
          select: {{s.harness, s.profile}, count(s.id)}
      )
    )
  end

  defp shown?(only, %{domain: domain}), do: only in [nil, domain || :work]

  # What a link for one domain hears of a pick: nothing but the program when its login is of the
  # other one.
  defp picked(pick, domains, only) do
    if pick[:profile] == nil or hears?(pick, domains, only),
      do: pick,
      else: pick |> Map.take([:mode, :harness, :saved?]) |> Map.merge(%{profile: nil, model: nil})
  end

  # What the small jobs and new threads and workers run on, a part for each domain that the link serves.
  defp models(:small, domains, only),
    do: job(JobModels.row(:small, served(House.settings(), domains, only), &House.choices_for/1))

  defp models(:ask, domains, only),
    do: job(JobModels.row(:ask, served(Model.settings(), domains, only), &Model.choices_for/1))

  defp models(:start, domains, only) do
    settings = served(StartModels.settings(), domains, only)
    job(JobModels.row(:start, settings, &StartModels.choices_for/1, StartModels.counts()))
  end

  defp served(settings, domains, only) do
    shown = &(&1 && hears?(&1, domains, only))

    for setting <- settings, only in [nil, setting.domain] do
      saved = if shown.(setting.saved), do: setting.saved
      automatic = if shown.(setting.automatic), do: setting.automatic
      %{setting | saved: saved, why: saved && setting.why, automatic: automatic}
    end
  end

  defp job(row) do
    for part <- row.parts do
      part
      |> Map.take([:domain, :saved, :why, :automatic])
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> seal(%{
        "off" => part.off?,
        "from_before" => part.from_before?,
        "agents" => part.agents,
        "choices" =>
          for(
            choice <- row.choices[part.domain],
            do: Map.put(choice_json(choice), "models", choice.models)
          )
      })
    end
  end

  # What an older Ontic shows and changes: the first of them, as the one pick it knows.
  defp model([part | _]) do
    pick = part["saved"] || part["automatic"] || %{harness: :claude, profile: nil, model: nil}

    Map.merge(
      Map.new(~w(harness profile model label account)a, &{to_string(&1), pick[&1]}),
      %{"saved" => part["saved"] != nil, "choices" => part["choices"], "seen" => part["seen"]}
    )
  end

  defp model([]), do: seal(%{"harness" => "claude", "choices" => []})

  defp hears?(pick, domains, only) do
    only == nil or
      shown?(only, %{domain: Domains.mapped_domain(domains, {pick.harness, pick.profile})})
  end

  defp images(domains, only) do
    setting = ImageGen.setting()
    choices = ImageGen.choices(domains)
    auto = ImageGen.resolve(nil, %{setting | mode: :auto}, choices)
    auto = auto && picked(auto, domains, only)
    choices = Enum.filter(choices, &shown?(only, &1))
    setting = picked(setting, domains, only)

    seal(Map.new(~w(mode harness profile)a, &{to_string(&1), setting[&1]}), %{
      "account" => account(setting),
      "auto" =>
        auto && auto.profile &&
          %{"harness" => auto.harness, "name" => account(auto) || auto.profile},
      "choices" => Enum.map(one_each(choices, setting), &choice_json/1)
    })
  end

  defp one_each(choices, %{harness: harness, profile: profile}),
    do: Logins.one_each(choices, {harness, profile})

  defp choice_json(choice),
    do: %{
      "harness" => choice.harness,
      "profile" => choice.profile,
      "domain" => choice.domain,
      "account" => account(choice)
    }

  defp account(%{profile: nil}), do: nil
  defp account(%{harness: harness, profile: profile}), do: Logins.name({harness, profile})

  @doc """
  One change of the owner from a linked machine: `set` names the part, and `seen` is what the page
  had of it. `only` is the one domain the link serves, or nil for both.
  """
  @spec run(map(), Domains.domain() | nil) :: :ok | {:error, String.t()}
  def run(params, only \\ nil)

  def run(%{"set" => "mark", "seen" => seen, "domain" => domain} = params, only)
      when domain in ["work", "personal"] do
    with true <- marks?(only) || {:error, "That is changed on #{Instances.name()}."},
         %{} = login <- login(params, only),
         :ok <- same(login, seen) do
      domain = String.to_existing_atom(domain)
      saved(mark(pair(login), domain))
    end
  end

  def run(params, only) do
    case LinkedReach.run(params, only) do
      nil -> set(params, only)
      :stale -> {:error, @stale}
      answer -> answer
    end
  end

  defp mark(login, domain) do
    with {:ok, _row} = marked <- AccountMarks.mark(login, domain) do
      Shell.tell_usage(login, domain)
      marked
    end
  end

  defp set(%{"set" => "limits", "seen" => seen, "values" => %{} = values}, _only) do
    {limits, version} = Settings.limits()
    values = Map.take(values, Map.keys(Schema.limits()))

    with :ok <- same(seal(%{"values" => limits}), seen) do
      case Settings.put_limits(:owner, values, version) do
        {:ok, _saved} -> :ok
        {:error, {:stale, _version}} -> {:error, @stale}
        {:error, :invalid_settings} -> {:error, "Enter whole numbers within the limits shown."}
        {:error, _why} -> failed()
      end
    end
  end

  defp set(%{"set" => "program", "seen" => seen, "on" => on?} = params, _only)
       when is_boolean(on?) do
    with %{"harness" => harness} = program <- find(programs(), params, ["harness"]),
         :ok <- same(program, seen) do
      saved(Harnesses.set(:owner, harness, on?))
    end
  end

  # The row stands for the account, so for each profile signed in to it.
  defp set(%{"set" => "login", "seen" => seen, "on" => on?} = params, only)
       when is_boolean(on?) do
    with %{} = login <- login(params, only), :ok <- same(login, seen) do
      for one <- Logins.same(pair(login)), reduce: :ok do
        :ok -> saved(Domains.set_profile_disabled(:owner, one, not on?))
        error -> error
      end
    end
  end

  defp set(%{"set" => "note", "seen" => seen, "note" => note} = params, only)
       when is_binary(note) do
    with %{} = login <- login(params, only), :ok <- same(login, seen) do
      saved(Domains.set_profile_note(:owner, pair(login), String.slice(note, 0, 500)))
    end
  end

  # An older Ontic changes the one pick it sees.
  defp set(%{"set" => "model", "seen" => seen, "profile" => _} = params, only) do
    case models(:small, Domains.snapshot(nil), only) do
      [%{"domain" => domain} | _] ->
        pick =
          params |> Map.take(~w(harness profile model)) |> Map.put("domain", to_string(domain))

        set(%{"set" => "models", "picks" => [Map.put(pick, "seen", seen)]}, only)

      [] ->
        failed()
    end
  end

  # An older Ontic knows the small jobs alone and does not name them.
  defp set(%{"set" => "models", "picks" => [_ | _] = picks} = params, only) do
    {job, module} =
      case params["job"] do
        "start" -> {:start, StartModels}
        "ask" -> {:ask, Model}
        _small -> {:small, House}
      end

    parts = models(job, Domains.snapshot(nil), only)

    picks =
      for %{"seen" => seen} = pick <- picks do
        with %{"domain" => domain} = part <- find(parts, pick, ["domain"]),
             :ok <- same(part, seen),
             do: {domain, picked(pick)}
      end

    Enum.find(picks, &match?({:error, _why}, &1)) || saved(module.save_picks(picks))
  end

  defp set(%{"set" => "images", "seen" => seen, "mode" => mode} = params, only) do
    wanted =
      case {mode, params} do
        {"auto", _params} -> :auto
        {"off", _params} -> :off
        {"custom", %{"harness" => "" <> _ = h, "profile" => "" <> _ = p}} -> {h, p}
        _other -> nil
      end

    with true <- wanted != nil || {:error, "That profile cannot make images here."},
         :ok <- same(images(Domains.snapshot(nil), only), seen),
         do: saved(ImageGen.save(wanted))
  end

  defp set(%{"set" => "weight", "seen" => seen, "weight" => weight}, _only)
       when weight in ["automatic" | @weights] do
    with :ok <- same(seal(%{"weight" => to_string(Weight.saved() || "automatic")}), seen),
         do: saved(Weight.save(Weight.parse(weight)))
  end

  defp set(_params, _only),
    do: {:error, "#{Instances.name()} has no such setting. Update both machines."}

  defp login(params, only),
    do: find(logins(Domains.snapshot(nil), only), params, ["harness", "profile"])

  defp pair(%{"harness" => harness, "profile" => profile}), do: {harness, profile}

  defp picked(%{"harness" => "" <> _ = harness, "profile" => "" <> _ = profile} = pick),
    do: {harness, profile, pick["model"], pick["effort"]}

  defp picked(_automatic), do: :automatic

  defp find(rows, params, keys) do
    wanted = Enum.map(keys, &params[&1])
    found = Enum.find(rows, fn row -> Enum.map(keys, &to_string(row[&1])) == wanted end)
    found || {:error, "That is not there any more."}
  end

  defp same(%{"seen" => seen}, seen), do: :ok
  defp same(_part, _seen), do: {:error, @stale}

  defp saved(:ok), do: :ok
  defp saved({:ok, _saved}), do: :ok
  defp saved({:error, why}) when is_binary(why), do: {:error, why}
  defp saved({:error, _why}), do: failed()

  defp failed, do: {:error, "#{Instances.name()} could not save that. Try again."}

  ## The machine that asks

  @doc """
  The linked machines whose settings the owner sees from here, each with nil when it can be asked
  now, else why not. One that shows this machine a part of itself only is not among them.
  """
  @spec machines() :: [{String.t(), String.t() | nil}]
  def machines do
    for {name, why} <- LinkedAsk.machines("settings"),
        not shut?(name),
        do: {name, why}
  end

  defp shut?(name),
    do: match?(%{snapshot: %{"capabilities" => %{"settings" => false}}}, Store.get(name))

  @doc "The settings of the machine `name`, or why there are none."
  @spec read(String.t()) :: {:ok, t()} | {:error, String.t()}
  def read(name) do
    with {^name, nil} <- List.keyfind(machines(), name, 0),
         {:ok, body} <- LinkedAsk.get(name, @path),
         {:ok, settings} <- parsed(body) do
      {:ok, settings}
    else
      nil -> {:error, "The settings of #{name} are changed on #{name}."}
      {^name, why} -> {:error, why}
      :error -> {:error, other(name)}
      {:error, why} -> {:error, LinkedAsk.unread(name, why, "settings")}
    end
  end

  @doc "Sends one change of the owner to the machine `name`, once. Answers its settings after it."
  @spec change(String.t(), map()) :: {:ok, t()} | {:error, String.t()}
  def change(name, params) do
    with {:ok, body} <- LinkedAsk.post(name, @path, params),
         {:ok, settings} <- parsed(body) do
      {:ok, settings}
    else
      :error ->
        {:error, other(name)}

      {:error, :late} ->
        {:error, "#{name} did not answer. Look at the setting before you try again."}

      {:error, why} ->
        {:error, LinkedAsk.undone(name, why)}
    end
  end

  defp other(name), do: "#{name} runs another version of Ontic. Update both."

  defp parsed(
         %{
           "limits" => %{"values" => %{} = limits, "seen" => limits_seen},
           "programs" => programs,
           "logins" => logins,
           "images" => %{"seen" => _} = images,
           "weight" => %{"weight" => weight, "seen" => weight_seen}
         } = body
       )
       when is_list(programs) and is_list(logins) do
    limits = for {key, n} <- limits, Schema.limit?(key, n), into: %{}, do: {key, n}

    {:ok,
     %{
       limits: %{values: limits, seen: limits_seen},
       wakes_today: if(is_integer(body["wakes_today"]), do: body["wakes_today"], else: 0),
       programs:
         for(
           %{"seen" => seen} = program <- programs,
           harness = harness(program),
           do: %{
             harness: harness,
             on?: program["on"] == true,
             installed?: program["installed"] == true,
             seen: seen
           }
         ),
       logins:
         for(
           %{"seen" => seen} = login <- logins,
           place = place(login),
           do:
             Map.merge(place, %{
               on?: login["on"] == true,
               note: word(login["note"]),
               signed_in?: login["signed_in"],
               running: if(is_integer(login["running"]), do: login["running"], else: 0),
               seen: seen
             })
         ),
       # An older Ontic does not say.
       marks?: if(is_boolean(body["marks"]), do: body["marks"]),
       # An older Ontic has one pick for both domains.
       models:
         for(
           {job, parts} <- [start: body["start"], small: body["models"], ask: body["ask"]],
           is_list(parts),
           do: job_row(job, parts)
         ),
       images: %{
         mode: Enum.find(~w(auto custom off), "auto", &(&1 == images["mode"])),
         harness: harness(images),
         profile: word(images["profile"]),
         account: word(images["account"]),
         auto: auto(images["auto"]),
         choices: choices(images),
         seen: images["seen"]
       },
       weight: %{
         weight: Enum.find(["automatic" | @weights], "automatic", &(&1 == weight)),
         seen: weight_seen
       },
       reach: LinkedReach.parsed(body["reach"]),
       servers: LinkedServers.parsed(body["servers"]),
       github: LinkedGithub.parsed(body["github"])
     }}
  end

  defp parsed(_other), do: :error

  # As `OnticWeb.JobModels` shows them.
  defp job_row(job, parts) do
    parts =
      for %{"seen" => seen} = part <- parts, domain = domain(part["domain"]) do
        %{
          job: job,
          domain: domain,
          agents: agents(part["agents"]),
          saved: pick(part["saved"]),
          why: word(part["why"]),
          automatic: pick(part["automatic"]),
          off?: part["off"] == true,
          from_before?: part["from_before"] == true,
          choices: choices(part),
          seen: seen
        }
      end

    %{job: job, parts: parts, choices: Map.new(parts, &{&1.domain, &1.choices})}
  end

  defp agents(%{"follow" => follow, "own" => own}) when is_integer(follow) and is_integer(own),
    do: %{follow: follow, own: own}

  defp agents(_none), do: nil

  defp pick(%{"profile" => "" <> _ = profile, "model" => "" <> _ = model} = pick) do
    harness = harness(pick)

    harness &&
      %{
        harness: harness,
        profile: profile,
        model: model,
        effort: word(pick["effort"]),
        label: word(pick["label"]) || model,
        account: word(pick["account"])
      }
  end

  defp pick(_none), do: nil

  defp choices(part) do
    for choice <- List.wrap(part["choices"]), place = place(choice) do
      models =
        for %{"id" => "" <> _ = id, "label" => "" <> _ = label} = model <-
              List.wrap(choice["models"]),
            do: %{
              id: id,
              label: label,
              efforts: Enum.filter(List.wrap(model["efforts"]), &is_binary/1)
            }

      Map.put(place, :models, models)
    end
  end

  # A program or a domain that this Ontic does not know stays out.
  defp place(%{"profile" => "" <> _ = profile} = row) do
    harness = harness(row)
    domain = domain(row["domain"])

    if harness && domain,
      do: %{harness: harness, profile: profile, domain: domain, account: word(row["account"])}
  end

  defp place(_row), do: nil

  defp domain(name), do: Enum.find(@domains, &(Atom.to_string(&1) == name))

  defp auto(%{"name" => "" <> _ = name} = auto) do
    harness = harness(auto)
    harness && %{harness: harness, name: name}
  end

  defp auto(_none), do: nil

  defp harness(%{"harness" => name}), do: Enum.find(@harnesses, &(Atom.to_string(&1) == name))
  defp harness(_none), do: nil

  defp word("" <> _ = word) when word != "", do: word
  defp word(_none), do: nil
end
