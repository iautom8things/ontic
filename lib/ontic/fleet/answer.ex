defmodule Ontic.Fleet.Answer do
  @moduledoc """
  What an answer of a linked machine means when it is no plain yes
  (ontic.platform.peer_answers). Every client of a peer asks this, so one status
  reads the same everywhere.

    * 502 and 503: that machine restarts or is away, `:offline`. What can wait goes out
      again by itself, under the same message id. With the header `x-ontic-database: gone`
      it runs and its database does not answer.
    * 504: no answer came in time, `:timeout`. The request may have arrived.
    * any other 5xx: a fault over there. Nothing tries that again by itself.

  Words name the machine as this one knows it. A machine writes its own name into what it
  refuses, which can be its host name, so `named/2` puts the right one in.
  """

  alias Ontic.Fleet.Served

  @doc "Marks what `req` answers with the machine `name` it goes to, for `from/1`, and keeps what that machine serves."
  @spec to(Req.Request.t(), String.t()) :: Req.Request.t()
  def to(req, name) do
    Req.Request.append_response_steps(req,
      ontic_answer: fn {req, response} ->
        Served.learn(name, Req.Response.get_header(response, "x-ontic-serves"))
        Served.learn_keeps(name, Req.Response.get_header(response, "x-ontic-keeps-copies"))
        Served.learn_temporary(name, Req.Response.get_header(response, "x-ontic-temporary"))
        {req, Req.Response.put_private(response, :ontic_answer, {name, req.method != :get})}
      end
    )
  end

  @doc "The machine `response` came from, and whether its request sent something."
  @spec from(Req.Response.t()) :: {String.t(), boolean()}
  def from(response),
    do: Req.Response.get_private(response, :ontic_answer, {"That machine", true})

  @doc "What a status with no words of its own means."
  @spec meaning(non_neg_integer()) :: :offline | :timeout | :fault | :refused
  def meaning(status) when status in [502, 503], do: :offline
  def meaning(504), do: :timeout
  def meaning(status) when status >= 500, do: :fault
  def meaning(_status), do: :refused

  @doc "The same in words. `sent?` says whether the request asked `name` to do something."
  @spec words(non_neg_integer(), String.t(), boolean()) :: String.t()
  def words(status, name, sent?) do
    case {meaning(status), sent?} do
      {:offline, _} -> "#{name} is restarting or away."
      {:timeout, _} -> "#{name} did not answer in time."
      {:fault, true} -> "#{name} had an error, so it is not known whether this arrived there."
      {:fault, false} -> "#{name} had an error and could not answer."
      {:refused, _} -> "#{name} refused that and gave no reason."
    end
  end

  @doc "`words/3` for `response`, which came over a request that `to/2` marked."
  @spec words(Req.Response.t()) :: String.t()
  def words(%Req.Response{status: status} = response) do
    {name, sent?} = from(response)

    cond do
      long = Req.Response.get_private(response, :ontic_too_long) -> long
      Req.Response.get_header(response, "x-ontic-database") == ["gone"] -> database(name)
      true -> words(status, name, sent?)
    end
  end

  @doc "That the machine `name` runs without its database."
  @spec database(String.t()) :: String.t()
  def database(name), do: "#{name}'s database does not answer."

  @doc """
  The words `text` of a refusal or an error that the machine `name` wrote, with its own
  name for itself replaced by `name`. Never what an agent or a person wrote.
  """
  @spec named(String.t(), String.t()) :: String.t()
  def named(text, name) do
    case Ontic.Instances.calls_itself(name) do
      nil -> text
      own -> String.replace(text, ~r/(?<![\w.-])#{Regex.escape(own)}(?![\w-])/, name)
    end
  end
end
