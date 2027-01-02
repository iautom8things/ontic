defmodule Ontic.Terminals.Apart do
  @moduledoc """
  How Ontic starts a server of terminals, which must go on when Ontic ends. On Linux it runs as a
  service of the user's systemd, since a stop of Ontic's own service would end everything Ontic
  started. Elsewhere such a server leaves Ontic's process group by itself.

  Nothing of Ontic's own environment reaches a terminal. The server gets the one a command routine
  gets (`Ontic.CommandRoutines.Environment.base/0`).
  """
  alias Ontic.CommandRoutines.Environment

  @doc "Whether what starts here goes on when Ontic ends."
  @spec persistent?() :: boolean()
  def persistent?, do: not linux?() or systemd?()

  @doc "The command line that starts `program`, which leaves a server behind and ends, apart from Ontic."
  @spec command(String.t(), [String.t()], String.t(), String.t()) :: {String.t(), [String.t()]}
  def command(program, args, unit, description) do
    if linux?() and systemd?(),
      do: service(program, args, unit, description),
      else: {program, args}
  end

  defp service(program, args, unit, description) do
    id = 4 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

    # A shell that runs out of memory must not take the other terminals with it.
    options =
      ["--user", "--quiet", "--collect", "--service-type=forking", "-p", "OOMPolicy=continue"] ++
        ["--unit=#{unit}-#{id}", "--description=#{description}"]

    # systemd puts a variable of its own where a $ stands.
    {"systemd-run", options ++ ["--", program | Enum.map(args, &String.replace(&1, "$", "$$"))]}
  end

  @doc "The environment of the server, by name."
  @spec environment() :: [{String.t(), String.t()}]
  def environment do
    base = Environment.base()
    # Without one, the server takes the shell of the user's account.
    base = if System.get_env("SHELL"), do: base, else: List.keydelete(base, "SHELL", 0)

    # How a program in the terminal finds the user's own services.
    extra =
      for name <- ~w(XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS),
          value = System.get_env(name),
          do: {name, value}

    List.keydelete(base, "TERM", 0) ++ extra
  end

  defp linux?, do: :os.type() == {:unix, :linux}

  defp systemd? do
    runtime = System.get_env("XDG_RUNTIME_DIR")
    runtime != nil and File.exists?(Path.join(runtime, "systemd/private"))
  end
end
