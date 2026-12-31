defmodule OnticWeb.Peer.EventsController do
  @moduledoc """
  Events of the services this machine is signed in to, for places on a linked one
  (ontic.events.linked). `Ontic.Events.Linked` holds what goes over the link. The domain comes
  from the key that matched, never from the request.

    * `GET /peer/v1/agent/events` - the logins that are connected here.
    * `POST /peer/v1/agent/events/check` - whether the service takes the kinds and resources of
      `filter`.
    * `POST /peer/v1/agent/events/read` - takes all `wishes` of that machine for one login and
      the events it has (`have`), and answers those that still wait for it.
    * `POST /peer/v1/agent/events/offer` - takes a login that the owner gave this machine to keep
      (ontic.events.home).
    * `POST /peer/v1/agent/events/page` - reads a login here for the machine that keeps it.
    * `POST /peer/v1/agent/events/ready` - whether a login here can be read for that machine.
    * `POST /peer/v1/operator/threads/:slug/events` - the owner there subscribes that agent or
      thread here to a login of that machine, or with `here` to one of this machine.

  The other three are for the owner's page there and no agent: the subscriptions here
  (`GET /peer/v1/operator/events`), what one of them matched (`GET /peer/v1/operator/events/:id`)
  and one tap on it (`POST /peer/v1/operator/events`, `id` and `action`).
  `OnticWeb.LinkedSubscriptions` answers and asks.

  So are the logins here with their switches (`GET` and `POST /peer/v1/operator/event_logins`) and
  what there is to choose from in one (`GET /peer/v1/operator/event_choices`), which
  `OnticWeb.LinkedLogins` answers and asks.
  """
  use OnticWeb, :controller

  alias Ontic.Events
  alias Ontic.Events.{Home, Linked}
  alias OnticWeb.{LinkedLogins, LinkedSubscriptions}
  alias OnticWeb.ThreadLive.Thread

  def index(conn, _params), do: json(conn, Linked.tell_logins(domain(conn)))

  def check(conn, params),
    do: answer(conn, Linked.tell_check(conn.assigns.peer_name, domain(conn), params))

  def read(conn, params),
    do: answer(conn, Linked.tell(conn.assigns.peer_name, domain(conn), params))

  def offer(conn, params),
    do: answer(conn, Home.take(conn.assigns.peer_name, domain(conn), params))

  def page(conn, params),
    do: answer(conn, Home.tell_page(conn.assigns.peer_name, domain(conn), params))

  def ready(conn, params),
    do: answer(conn, Home.tell_ready(conn.assigns.peer_name, domain(conn), params))

  def subscribe(conn, %{"slug" => slug} = params) do
    machine = if params["here"] == true, do: "", else: conn.assigns.peer_name

    wish =
      params |> Map.take(~w(provider workspace login filter)) |> Map.put("machine", machine)

    # A link with one domain comes here only for what it shares (OnticWeb.Peer.Scope).
    with %Thread{key: key} <- Thread.load(slug),
         target = target(key),
         true <- Events.domain(target) in conn.assigns.peer_domains do
      case Events.subscribe(target, :owner, wish) do
        {:ok, subscription} -> json(conn, %{status: subscription.status})
        {:error, why} -> answer(conn, {:error, why})
      end
    else
      _none_or_other_domain -> answer(conn, {:error, "There is no such agent here."})
    end
  end

  def list(conn, params) do
    since =
      case DateTime.from_iso8601(to_string(params["since"])) do
        {:ok, at, _offset} -> at
        {:error, _none} -> DateTime.add(DateTime.utc_now(), -1, :day)
      end

    json(conn, LinkedSubscriptions.answer(conn.assigns.peer_domains, since))
  end

  def matches(conn, %{"id" => id}),
    do: answer(conn, LinkedSubscriptions.matches(id, conn.assigns.peer_domains))

  def act(conn, params) do
    with {:ok, now} <- LinkedSubscriptions.run(params, conn.assigns.peer_domains),
         do: json(conn, Map.put(now, "done", true)),
         else: (error -> answer(conn, error))
  end

  def logins(conn, _params), do: json(conn, LinkedLogins.answer(conn.assigns.peer_domains))

  def turn(conn, params) do
    with :ok <- LinkedLogins.turn(params, conn.assigns.peer_domains),
         do: json(conn, %{"done" => true}),
         else: (error -> answer(conn, error))
  end

  def choices(conn, params),
    do: answer(conn, LinkedLogins.choices(params, conn.assigns.peer_domains))

  defp target({:chat, id}), do: {:agent, id}
  defp target({kind, id}), do: {kind, id}

  defp answer(conn, {:ok, answer}), do: json(conn, answer)
  defp answer(conn, {:error, why}), do: conn |> put_status(422) |> json(%{error: why})

  defp domain(%{assigns: %{peer_scope: :agent_work}}), do: :work
  defp domain(%{assigns: %{peer_scope: :agent_personal}}), do: :personal
end
