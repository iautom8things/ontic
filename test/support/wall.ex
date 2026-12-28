defmodule Ontic.TestWall do
  @moduledoc """
  Whether this machine really has a wall for the clean room of a trial. It tries the system's own
  wall without Ontic's code, so a fault in that code still fails a test. A GitHub runner has none.
  """

  @spec works?() :: boolean()
  def works? do
    [program | args] = wall(:os.type())

    File.exists?(program) and
      match?(
        {_, 0},
        System.cmd(program, args ++ ["/bin/sh", "-c", "true"], stderr_to_stdout: true)
      )
  end

  defp wall({:unix, :darwin}),
    do: ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)"]

  defp wall(_linux), do: ~w(/usr/bin/bwrap --ro-bind / /)
end
