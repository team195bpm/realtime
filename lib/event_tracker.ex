defmodule EventTracker.Application do
  use Application

  @impl true
  def start(_type, _args) do
    EventTracker.DBInit.init!()

    children = [
      {Phoenix.PubSub, name: EventTracker.PubSub},
      EventTracker.Endpoint
    ]

    opts = [strategy: :one_for_one, name: EventTracker.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def stop(_state) do
    # Runs after Endpoint and PubSub have stopped, while Mnesia is still up
    :mnesia.dump_log()
    :ok
  end
end

defmodule EventTracker.DBInit do
  require Logger

  def init! do
    node = node()
    dir = Application.fetch_env!(:mnesia, :dir) |> List.to_string()
    File.mkdir_p!(dir)

    Logger.info("Initializing Mnesia on node #{inspect(node)} at #{dir}")

    # 1. Create on-disk schema once (safe to re-run; ignores :already_exists)
    case :mnesia.create_schema([node]) do
      :ok ->
        Logger.info("Created new Mnesia disk schema.")

      {:error, {^node, {:already_exists, ^node}}} ->
        Logger.info("Existing Mnesia schema found on disk.")

      {:error, reason} ->
        raise "Failed to create Mnesia schema on #{inspect(node)}: #{inspect(reason)}"
    end

    # 2. Start Mnesia
    :ok = :mnesia.start()

    # 3. Ensure :registrations table exists with disc_copies
    case :mnesia.create_table(:registrations, attributes: [:key, :count], disc_copies: [node]) do
      {:atomic, :ok} ->
        Logger.info("Created :registrations table.")

      {:aborted, {:already_exists, :registrations}} ->
        Logger.info("Loaded existing :registrations table.")

      {:aborted, {:bad_type, :registrations, :disc_copies, ^node}} ->
        raise """
        Mnesia refused disc_copies for node #{inspect(node)}.
        This usually means the directory #{dir} has a schema created under a different RELEASE_NODE,
        or Mnesia was started with a RAM-only schema. Refusing to delete data.
        """

      other ->
        raise "Fatal Mnesia table error: #{inspect(other)}"
    end

    # 4. Block until table is loaded from disk
    case :mnesia.wait_for_tables([:registrations], 15_000) do
      :ok ->
        Logger.info("Mnesia ready.")

      {:timeout, bad_tables} ->
        raise "Timed out waiting for Mnesia tables: #{inspect(bad_tables)}"

      {:error, reason} ->
        raise "Mnesia wait_for_tables failed: #{inspect(reason)}"
    end
  end
end

defmodule EventTracker.DB do
  def get_all(event_id) do
    eid = to_string(event_id)

    transaction = fn ->
      match_head = {:registrations, {eid, :"$1"}, :"$2"}
      :mnesia.select(:registrations, [{match_head, [], [{{:"$1", :"$2"}}]}])
    end

    case :mnesia.transaction(transaction) do
      {:atomic, res} -> Enum.map(res, fn {c, n} -> %{category: c, count: n} end)
      _ -> []
    end
  end

  def increment(event_id, category_id) do
    key = {to_string(event_id), to_string(category_id)}

    transaction = fn ->
      current =
        case :mnesia.read(:registrations, key) do
          [{_, ^key, c}] -> c
          [] -> 0
        end

      :mnesia.write({:registrations, key, current + 1})
      current + 1
    end

    {:atomic, res} = :mnesia.transaction(transaction)
    res
  end

  def reset(event_id, category_id) do
    key = {to_string(event_id), to_string(category_id)}

    transaction = fn ->
      :mnesia.write({:registrations, key, 0})
      0
    end

    {:atomic, 0} = :mnesia.transaction(transaction)
    0
  end

  def set(event_id, category_id, count) do
    key = {to_string(event_id), to_string(category_id)}

    transaction = fn ->
      :mnesia.write({:registrations, key, count})
      count
    end

    {:atomic, val} = :mnesia.transaction(transaction)
    val
  end
end

defmodule EventTracker.EventChannel do
  use Phoenix.Channel

  def join("event:" <> event_id, _, socket) do
    send(self(), {:after_join, event_id})
    {:ok, socket}
  end

  def handle_info({:after_join, eid}, socket) do
    push(socket, "initial_state", %{data: EventTracker.DB.get_all(eid)})
    {:noreply, socket}
  end
end

defmodule EventTracker.UserSocket do
  use Phoenix.Socket
  channel("event:*", EventTracker.EventChannel)
  def connect(_, socket, _), do: {:ok, socket}
  def id(_), do: nil
end

defmodule EventTracker.ErrorJSON do
  def render(t, _), do: %{errors: %{detail: Phoenix.Controller.status_message_from_template(t)}}
end

defmodule EventTracker.Router do
  use Phoenix.Router

  pipeline :api do
    plug(:accepts, ["json"])
  end

  scope "/api", EventTracker do
    pipe_through(:api)
    post("/register", RegistrationController, :create)
    post("/reset", RegistrationController, :reset)
    post("/set", RegistrationController, :set)
    get("/events/:event_id/counts", RegistrationController, :counts)
  end
end

defmodule EventTracker.RegistrationController do
  use Phoenix.Controller

  def create(conn, %{"event_id" => e, "category_id" => c}) do
    n = EventTracker.DB.increment(e, c)
    EventTracker.Endpoint.broadcast!("event:#{e}", "update", %{category: to_string(c), count: n})
    json(conn, %{status: "ok", count: n})
  end

  def reset(conn, %{"event_id" => e, "category_id" => c}) do
    EventTracker.DB.reset(e, c)
    EventTracker.Endpoint.broadcast!("event:#{e}", "update", %{category: to_string(c), count: 0})
    json(conn, %{status: "ok", count: 0})
  end

  def set(conn, %{"event_id" => e, "category_id" => c, "count" => count}) do
    EventTracker.DB.set(e, c, count)

    EventTracker.Endpoint.broadcast!("event:#{e}", "update", %{
      category: to_string(c),
      count: count
    })

    json(conn, %{status: "ok", count: count})
  end

  def counts(conn, %{"event_id" => e}) do
    data = EventTracker.DB.get_all(e)
    json(conn, %{status: "ok", counts: data})
  end
end

defmodule EventTracker.Endpoint do
  use Phoenix.Endpoint, otp_app: :event_tracker
  socket("/socket", EventTracker.UserSocket, websocket: [path: "/websocket"], longpoll: false)

  def config_change(c, _n, r) do
    EventTracker.Endpoint.config_change(c, r)
    :ok
  end

  plug(Plug.Parsers, parsers: [:json], pass: ["application/json"], json_decoder: Jason)
  plug(EventTracker.Router)
end
