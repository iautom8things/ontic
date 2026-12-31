defmodule OnticWeb.LinkedSignIns do
  @moduledoc """
  The sign-in to a login of an agent on a machine (ontic.platform.sign_ins), for the owner's page
  there and on a linked machine. Both ask with `ask/2`, so both show the same steps.

  A link, a one-time code and the names of the login cross the link, never a login itself. The code
  that a browser shows for Claude and Antigravity is a secret. It goes from the page to the program
  once and stands in no state, log or retry on either side, so every step with it is guarded.
  """
  require Logger

  alias Ontic.{Domains, Instances, Paths, SignIns}
  alias OnticWeb.LinkedAsk

  @path "/peer/v1/operator/settings/sign_ins"
  @programs [:github | SignIns.harnesses()]
  @failed "It could not do that. Try again."
  @most_code 4_000

  @type t :: %{sign_in: map() | nil, makes: [atom()], old_login: :stays | :goes_first | :may_go}

  ## The machine that answers

  @doc "The sign-in that runs here and the programs it can make a login for."
  @spec answer() :: map()
  def answer, do: %{"sign_in" => json(SignIns.current()), "makes" => SignIns.makes()}

  @doc "The sign-in `now` as it goes over a link."
  @spec json(SignIns.t() | nil) :: map() | nil
  def json(nil), do: nil

  def json(now) do
    %{
      "id" => now.id,
      "program" => to_string(now.program),
      "profile" => now.profile,
      "state" => to_string(now.state),
      "url" => now.url,
      "code" => now.code,
      "asks_code" => now.asks_code?,
      "why" => now.why,
      "ends_at" => DateTime.to_iso8601(now.ends_at),
      "counts_as" => if(now.state == :done, do: counts_as(now))
    }
  end

  # What a login that nobody marked may do from now on: nothing until it is marked, or work.
  defp counts_as(%{profile: nil}), do: nil

  defp counts_as(%{program: program, profile: profile}) do
    cond do
      Map.has_key?(Domains.snapshot(nil).profiles, {program, profile}) -> nil
      Instances.local_domains() == [:work] -> "work"
      true -> "nothing"
    end
  end

  @doc "One tap of the owner, here or over a link that sees all of this machine."
  @spec run(map()) :: {:ok, map()} | {:error, %{atom() => String.t()}}
  def run(params), do: guarded(fn -> act(params) end)

  # A crash would write what it was given into the log, and that can be a code.
  defp guarded(act) do
    act.()
  catch
    kind, _reason ->
      Logger.error("a step of a sign-in failed (#{kind})")
      {:error, %{base: @failed}}
  end

  defp act(%{"set" => "look"} = params) do
    program = program(params)
    profile = params["profile"]

    old = if program && is_binary(profile), do: SignIns.old_login(program, profile), else: :stays
    {:ok, Map.put(answer(), "old_login", to_string(old))}
  end

  defp act(%{"set" => "start", "profile" => "" <> _ = profile} = params) do
    case program(params) do
      nil -> {:error, %{base: @failed}}
      program -> started(SignIns.start(program, profile))
    end
  end

  defp act(%{"set" => "make", "profile" => name} = params) when is_binary(name) do
    program = program(params)

    cond do
      program == nil -> {:error, %{base: @failed}}
      open?() -> {:error, %{base: "A sign-in is open. End it first."}}
      true -> with :ok <- made(program, name), do: started(SignIns.start(program, name))
    end
  end

  defp act(%{"set" => "code", "id" => id, "code_token" => code}) when is_binary(code) do
    code = String.trim(code)

    if code != "" and byte_size(code) <= @most_code and code =~ ~r/\A[!-~]+\z/ do
      case SignIns.send_code(id, fn -> code end) do
        :ok -> {:ok, answer()}
        {:error, why} -> {:error, %{base: why}}
      end
    else
      {:error, %{code: "Paste the code that the browser shows."}}
    end
  end

  defp act(%{"set" => "cancel", "id" => id}) when is_binary(id) do
    :ok = SignIns.cancel(id)
    {:ok, answer()}
  end

  defp act(_params), do: {:error, %{base: @failed}}

  defp program(params),
    do: Enum.find(SignIns.harnesses(), &(to_string(&1) == to_string(params["program"])))

  defp open?, do: match?(%{state: s} when s in [:starting, :open, :checking], SignIns.current())

  defp made(program, name),
    do: with({:error, why} <- SignIns.make(program, name), do: {:error, %{name: why}})

  defp started({:ok, _now}), do: {:ok, answer()}
  defp started({:error, why}), do: {:error, %{base: why}}

  ## The machine that asks

  @doc "Sends one tap to `machine`, once, or does it here for nil."
  @spec ask(String.t() | nil, map()) :: {:ok, t()} | {:error, %{atom() => String.t()}}
  def ask(nil, params), do: with({:ok, answer} <- run(params), do: read(answer, "This machine"))

  def ask(machine, params) do
    guarded(fn ->
      case LinkedAsk.post(machine, @path, params, wait: :long) do
        {:ok, %{"errors" => %{} = errors}} ->
          {:error,
           for(
             field <- [:base, :name, :code],
             "" <> _ = why <- [errors[to_string(field)]],
             into: %{},
             do: {field, Paths.names_only(why)}
           )}

        {:ok, answer} ->
          read(answer, machine)

        {:error, why} ->
          {:error, %{base: LinkedAsk.undone(machine, why)}}
      end
    end)
  end

  defp read(answer, machine) do
    case parsed(answer) do
      nil -> {:error, %{base: "#{machine} runs another version of Ontic. Update both."}}
      sign_ins -> {:ok, sign_ins}
    end
  end

  @doc "What another machine told, or nil from an older Ontic."
  @spec parsed(term()) :: t() | nil
  def parsed(%{"makes" => makes} = answer) when is_list(makes) do
    %{
      sign_in: sign_in(answer["sign_in"]),
      makes:
        Enum.filter(
          SignIns.harnesses(),
          &(to_string(&1) in Enum.map(makes, fn m -> to_string(m) end))
        ),
      old_login:
        Enum.find([:goes_first, :may_go], :stays, &(to_string(&1) == answer["old_login"]))
    }
  end

  def parsed(_older), do: nil

  @doc "The sign-in as `json/1` wrote it. Its link is checked on this side too: the owner opens it here."
  @spec sign_in(term()) :: map() | nil
  def sign_in(%{"id" => "" <> _ = id, "program" => program, "state" => state} = now) do
    program = Enum.find(@programs, &(to_string(&1) == program))

    sign_in = %{
      id: id,
      program: program,
      profile: word(now["profile"]),
      state: Enum.find([:starting, :open, :checking, :done], :failed, &(to_string(&1) == state)),
      url: now["url"],
      code: word(now["code"]),
      asks_code?: now["asks_code"] == true,
      why: word(now["why"]),
      ends_at: time(now["ends_at"]),
      counts_as: Enum.find([:work, :nothing], &(to_string(&1) == now["counts_as"]))
    }

    cond do
      program == nil ->
        nil

      sign_in.state != :open or SignIns.link?(program, sign_in.url) ->
        sign_in

      true ->
        %{sign_in | state: :failed, url: nil, code: nil, why: "Ontic could not read the link."}
    end
  end

  def sign_in(_none), do: nil

  @doc "Whether it goes on, so that a page looks again."
  @spec open?(map() | nil) :: boolean()
  def open?(%{state: state}), do: state in [:starting, :open, :checking]
  def open?(nil), do: false

  @doc "The sign-in, but nil for one that ended a while ago, which says nothing about now."
  @spec fresh(map() | nil) :: map() | nil
  def fresh(%{state: state, ends_at: ends_at} = sign_in) when state in [:done, :failed] do
    if ends_at && DateTime.compare(ends_at, DateTime.utc_now()) == :gt, do: sign_in
  end

  def fresh(sign_in), do: sign_in

  defp word(word), do: if(is_binary(word) and word != "", do: word)

  defp time("" <> _ = text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _unreadable -> nil
    end
  end

  defp time(_none), do: nil
end
