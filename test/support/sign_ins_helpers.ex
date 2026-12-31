defmodule Ontic.SignInsHelpers do
  @moduledoc """
  Made-up programs in the place of those that sign in, and a runner of its own for the test. No
  test starts a real sign-in.
  """
  alias Ontic.{SignIns, TestEnv}

  @links %{
    github: "https://github.com/login/device",
    codex: "https://auth.openai.com/codex/device",
    grok: "https://auth.x.ai/device?user_code=AB12-CD34",
    claude: "https://claude.ai/oauth/authorize?code=true&state=made-up",
    antigravity: "https://accounts.google.com/o/oauth2/auth?client_id=made-up"
  }

  @doc """
  Puts a program that writes its link and a code, then waits, in the place of `program`. `finish`
  ends it with a status, `runs?` says whether it lives, `started?` whether it ever did, and `wrote`
  is what it says and no page may show. One that takes a code from the browser ends well with
  `right` and asks again else.

  As gh, `active` answers the account of its plain commands, `octocat` or the one in `opts`. A
  sign-in makes it `hubber`, and with `switches?: false` it can't be switched back.
  """
  def put!(dir, program \\ :github, opts \\ []) do
    {url, opts} = Keyword.pop(opts, :url, @links[program])
    dir = Path.join(dir, "sign-in-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "program")
    [wrote, right] = for _ <- 1..2, do: Base.encode16(:crypto.strong_rand_bytes(8))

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
    #{says(program, url)}
    #{waits(program, dir, right)}
    """)

    File.chmod!(path, 0o755)
    server = :"sign_ins_#{System.unique_integer([:positive])}"
    ExUnit.Callbacks.start_supervised!({SignIns, [name: server] ++ opts}, id: server)
    TestEnv.put(SignIns, commands: %{program => path}, managers: %{}, server: server)

    %{
      wrote: wrote,
      active: fn -> File.read!(Path.join(dir, "active")) end,
      right: right,
      runs?: fn -> runs?(dir) end,
      started?: fn -> File.exists?(Path.join(dir, "pid")) end,
      # A rename, so the program never reads half of it.
      finish: fn status ->
        File.write!(Path.join(dir, "new"), "#{status}")
        File.rename!(Path.join(dir, "new"), Path.join(dir, "finish"))
      end
    }
  end

  @doc "One more login `name` of `program` on this machine, with its home."
  def login!(dir, program, name) do
    root = Path.join(dir, "registry")
    home = Path.join(dir, "#{program}-#{name}")
    registry = Path.join(root, "#{program}-profiles")
    Enum.each([home, registry], &File.mkdir_p!/1)
    config = Path.join(registry, "config.json")

    there =
      case File.read(config) do
        {:ok, text} -> Jason.decode!(text)["profiles"]
        {:error, :enoent} -> %{}
      end

    profiles = Map.put(there, name, %{"config_dir" => home})
    File.write!(config, Jason.encode!(%{"profiles" => profiles}))
    TestEnv.put(Ontic.Runtime.Profiles, root: root, check_installed: false)
    home
  end

  @doc "A profile manager that adds the login it is told to make to that registry."
  def manager!(dir, program) do
    path = Path.join(dir, "#{program}-profile")
    registry = Path.join(dir, "registry/#{program}-profiles/config.json")

    File.write!(path, """
    #!/bin/sh
    [ "$1" = create ] || exit 1
    mkdir -p '#{dir}/#{program}-'"$2"
    printf '{"profiles": {"%s": {"config_dir": "#{dir}/#{program}-%s"}}}' "$2" "$2" > '#{registry}'
    """)

    File.chmod!(path, 0o755)
    env = Ontic.Env.get(SignIns, [])
    TestEnv.put(SignIns, Keyword.put(env, :managers, %{program => path}))
  end

  # The words of each program, as far as its source and its strings show them.
  defp says(_program, nil), do: "printf '! First copy your one-time code: AB12-CD34\\n' >&2"

  defp says(:github, url) do
    """
    printf '\\n! First copy your one-time code: \\033[1mAB12-CD34\\033[0m\\n' >&2
    printf 'Open this URL to continue in your web browser: #{url}\\n' >&2
    """
  end

  defp says(:codex, url) do
    """
    printf '1. Open this link in your browser and sign in to your account\\n   \\033[94m#{url}\\033[0m\\n'
    printf '2. Enter this one-time code \\033[90m(expires in 15 minutes)\\033[0m\\n   \\033[94mAB12-CD345\\033[0m\\n'
    """
  end

  defp says(:grok, url) do
    """
    printf 'To sign in, open this URL in your browser:\\n  #{url}\\n'
    printf 'Then enter this code:\\n  AB12-CD34\\n'
    """
  end

  defp says(:claude, url) do
    "printf \"Opening browser to sign in\\nIf the browser didn't open, visit: \\033]8;;#{url}\\007#{url}\\033]8;;\\007\\nPaste code here if prompted > \""
  end

  defp says(:antigravity, url) do
    "printf 'Open this URL in a browser to sign in with Google:\\n\\n  #{url}\\n\\nPaste the authorization code (or full callback URL) and press enter: '"
  end

  defp waits(program, _dir, right) when program in [:claude, :antigravity] do
    """
    [ -t 0 ] || exit 3
    while read -r code; do
      [ "$code" = '#{right}' ] && exit 0
      printf 'Invalid code: %s\\n' "$code"
    done
    exit 1
    """
  end

  # A program with a home of its own writes the login there.
  defp waits(program, dir, _right) do
    done =
      case program do
        :github -> "printf hubber > '#{dir}/active'"
        :codex -> ~s(echo new > "$CODEX_HOME/auth.json")
        :grok -> ~s(echo new > "$GROK_HOME/auth.json")
      end

    """
    while [ ! -s '#{dir}/finish' ]; do sleep 0.02; done
    status="$(cat '#{dir}/finish')"
    [ "$status" = 0 ] && #{done}
    exit "$status"
    """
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
