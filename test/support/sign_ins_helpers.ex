defmodule Ontic.SignInsHelpers do
  @moduledoc """
  A made-up program in the place of the one that signs in, and a runner of its own for the test.
  No test starts a real sign-in.
  """
  alias Ontic.{SignIns, TestEnv}

  @link "https://github.com/login/device"

  @doc """
  Puts a program that writes `url` and a code, then waits, in the place of gh. `finish` ends it with
  a code, `runs?` says whether it lives, and `wrote` is what it says and no page may show.

  `active` answers the account of its plain commands, `octocat` or the one in `opts`. A sign-in
  makes it `hubber`, and with `switches?: false` it can't be switched back.
  """
  def put!(dir, url \\ @link, opts \\ []) do
    dir = Path.join(dir, "sign-in-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "gh")
    wrote = Base.encode16(:crypto.strong_rand_bytes(8))

    link = if url, do: "printf 'Open this URL to continue in your web browser: #{url}\\n' >&2"

    {active, opts} = Keyword.pop(opts, :active, "octocat")
    {switches?, opts} = Keyword.pop(opts, :switches?, true)
    if active, do: File.write!(Path.join(dir, "active"), active)

    File.write!(path, """
    #!/bin/sh
    case "$1 $2" in
      "config get") cat '#{dir}/active' 2>/dev/null; exit;;
      "auth switch") #{switches?} && printf %s "$6" > '#{dir}/active'; exit;;
    esac
    echo $$ > '#{dir}/pid'
    echo '#{wrote}'
    printf '\\n! First copy your one-time code: \\033[1mAB12-CD34\\033[0m\\n' >&2
    #{link}
    while [ ! -s '#{dir}/finish' ]; do sleep 0.02; done
    [ "$(cat '#{dir}/finish')" = 0 ] && printf hubber > '#{dir}/active'
    exit "$(cat '#{dir}/finish')"
    """)

    File.chmod!(path, 0o755)
    server = :"sign_ins_#{System.unique_integer([:positive])}"
    ExUnit.Callbacks.start_supervised!({SignIns, [name: server] ++ opts}, id: server)
    TestEnv.put(SignIns, commands: %{github: [path]}, server: server)

    %{
      wrote: wrote,
      active: fn -> File.read!(Path.join(dir, "active")) end,
      runs?: fn -> runs?(dir) end,
      # A rename, so the program never reads half of it.
      finish: fn code ->
        File.write!(Path.join(dir, "new"), "#{code}")
        File.rename!(Path.join(dir, "new"), Path.join(dir, "finish"))
      end
    }
  end

  defp runs?(dir) do
    with {:ok, pid} <- File.read(Path.join(dir, "pid")),
         {_out, 0} <- System.cmd("/bin/kill", ["-0", String.trim(pid)], stderr_to_stdout: true),
         do: true,
         else: (_gone -> false)
  end

  @doc "The sign-in once it is in `state`."
  def wait_for(state) do
    until(fn -> match?(%{state: ^state}, SignIns.current()) end)
    SignIns.current()
  end

  def until(done?, tries \\ 500)
  def until(_done?, 0), do: ExUnit.Assertions.flunk("It did not happen within 5 seconds.")

  def until(done?, tries) do
    if done?.() do
      :ok
    else
      receive(after: (10 -> until(done?, tries - 1)))
    end
  end
end
