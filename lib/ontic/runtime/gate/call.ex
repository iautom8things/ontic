defmodule Ontic.Runtime.Gate.Call do
  @moduledoc """
  A tool call as `Ontic.Runtime.Gate.classify/2` reads it, made by
  `Ontic.Runtime.Gate.Normalize.call/2`: paths resolved, shell commands
  split into the simple commands they run, wrappers such as `bash -c`,
  `xargs` and `find -exec` opened, and substitutions read as commands
  of their own.

    * `tool`, `input` and `tool_use_id` as the harness gave them;
    * `server` and `mcp_tool` for an MCP tool: the server's name as the
      session knows it (a mount, a foreign server's display name, else the
      name in the tool) and the tool's own name. `own?` marks a server the
      program has set up itself (`Ontic.OwnServers`), and `source` is where that
      program says it comes from, nil when it does not say;
    * `command`, the exact shell command or patch;
    * `cwd`, resolved;
    * `cmds`, each simple command a shell call runs: `argv` (words with
      their resolved `path`, nil when unknown until the shell runs), its
      `cwd`, whether its stdin comes from a pipe, its heredoc or
      here-string text, and `via: :xargs` for a command xargs feeds or
      `via: :runner` for one `hc run` starts;
      or `%{unreadable: text}` for a nested command the parser cannot read;
    * `unreadable`, the command text when the shell parser cannot read it;
    * `deletes`, the resolved paths an `apply_patch` deletes;
    * `words` and `paths`, the normalized command and every resolved path,
      which the canonical digest (`digest/1`) hashes with the tool and the
      cwd. `session_key/1` is what Allow for this session matches on.
  """

  @type word :: %{text: String.t(), dynamic?: boolean(), path: String.t() | nil}
  @type cmd ::
          %{
            argv: [word()],
            cwd: String.t() | nil,
            piped?: boolean(),
            stdin: String.t() | nil,
            via: :xargs | :runner | nil
          }
          | %{unreadable: String.t()}

  @type t :: %__MODULE__{
          tool: String.t(),
          input: map(),
          tool_use_id: String.t() | nil,
          server: String.t() | nil,
          mcp_tool: String.t() | nil,
          own?: boolean(),
          source: String.t() | nil,
          command: String.t() | nil,
          cwd: String.t() | nil,
          cmds: [cmd()],
          unreadable: String.t() | nil,
          deletes: [String.t()],
          words: term(),
          paths: [String.t()]
        }

  defstruct tool: nil,
            input: %{},
            tool_use_id: nil,
            server: nil,
            mcp_tool: nil,
            own?: false,
            source: nil,
            command: nil,
            cwd: nil,
            cmds: [],
            unreadable: nil,
            deletes: [],
            words: [],
            paths: []

  @doc """
  The canonical digest of a normalized call: the tool, the normalized
  command, the resolved paths and the cwd. Whitespace between words does
  not change it.
  """
  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{} = call) do
    [call.tool, call.words, call.paths, call.cwd]
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc """
  The key a session allowance matches on: the tool and, for a shell call,
  the command's text. The words alone leave out the file it writes, the variables it
  sets and a sudo. More spaces between words make no other command.
  """
  @spec session_key(t()) :: String.t()
  def session_key(%__MODULE__{tool: tool} = call) when tool in ~w(Bash Monitor PowerShell),
    do: hash([tool, text(call)])

  def session_key(%__MODULE__{tool: tool}), do: hash([tool])

  # In quotes, behind a backslash and in a heredoc a space counts.
  defp text(%__MODULE__{unreadable: nil, command: "" <> command}) do
    if command =~ ~r/['"\\\n]/,
      do: command,
      else: command |> String.replace(~r/[ \t]+/, " ") |> String.trim(" ")
  end

  defp text(%__MODULE__{command: command}), do: command

  defp hash(term),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
      |> Base.encode16(case: :lower)
end
