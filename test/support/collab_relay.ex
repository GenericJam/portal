defmodule Portal.Test.CollabRelay do
  @moduledoc """
  A stand-in for omp's Collab relay and host, on localhost, for tests.

  Each WebSocket that connects (`/r/<room>?role=guest`) reports to the test
  process as `{:relay_connected, handler, %{path:, role:, port:}}` (`port`
  tells two relays apart); what the guest
  sends arrives as `{:relay_in, handler, binary}`. The test plays the host:
  `push/3` seals a host frame with the room key and sends it to the guest,
  `close/2` closes the connection with a relay close code.
  """

  alias Portal.Collab.Wire

  @doc "Starts the relay on a free port: `{server, port}`."
  def start(test \\ self()) do
    {:ok, server} =
      Bandit.start_link(
        plug: {__MODULE__.Router, test},
        ip: :loopback,
        port: 0,
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {server, port}
  end

  @doc "A guest link to `room` on the relay at `port`."
  def link(port, room, key, token \\ nil),
    do:
      "ws://localhost:#{port}/r/#{room}.#{Base.url_encode64(key <> (token || ""), padding: false)}"

  @doc "Sends a host frame to the guest behind `handler`."
  def push(handler, key, frame), do: send(handler, {:push, [{:binary, Wire.encode(frame, key)}]})

  @doc "Sends raw WebSocket frames (`{:text, json}`, `{:binary, bytes}`)."
  def push_raw(handler, frames), do: send(handler, {:push, frames})

  @doc "Closes the guest's connection with `code`."
  def close(handler, code), do: send(handler, {:close, code})

  @doc "Waits for the guest's next frame, opened with `key`."
  def receive_frame(key, timeout \\ 2_000) do
    receive do
      {:relay_in, _handler, data} ->
        {:ok, 0, frame} = Wire.decode(data, key)
        frame
    after
      timeout -> raise "no frame from the guest in #{timeout} ms"
    end
  end

  defmodule Router do
    @moduledoc false
    @behaviour Plug

    def init(test), do: test

    def call(conn, test) do
      conn = Plug.Conn.fetch_query_params(conn)

      state = %{
        test: test,
        path: conn.request_path,
        role: conn.query_params["role"],
        port: conn.port
      }

      conn
      |> Plug.Conn.upgrade_adapter(
        :websocket,
        {Portal.Test.CollabRelay.Handler, state, timeout: 60_000}
      )
      |> Plug.Conn.halt()
    end
  end

  defmodule Handler do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(state) do
      send(state.test, {:relay_connected, self(), Map.take(state, [:path, :role, :port])})
      {:ok, state}
    end

    @impl true
    def handle_in({data, opcode: :binary}, state) do
      send(state.test, {:relay_in, self(), data})
      {:ok, state}
    end

    def handle_in({_text, opcode: :text}, state), do: {:ok, state}

    @impl true
    def handle_info({:push, frames}, state), do: {:push, frames, state}
    def handle_info({:close, code}, state), do: {:stop, :normal, {code, "test"}, state}
    def handle_info(_msg, state), do: {:ok, state}

    @impl true
    def terminate(_reason, state) do
      send(state.test, {:relay_closed, self()})
      :ok
    end
  end
end
