defmodule Portal.Test.PushRelay do
  @moduledoc """
  A stand-in for the push relay (`Mix.Portal.Push`), on localhost, for tests.

  Each push it gets reports to the test process as `{:relay_push, json}`,
  the decoded request body. It answers what `answers` says for the push's
  token, `{status, json}`, else 200 `{"ok": true}`.
  """

  @doc """
  Starts the relay on a free port and points `$PORTAL_PUSH_RELAY` at it
  until the test exits.
  """
  def start(answers \\ %{}, test \\ self()) do
    {:ok, server} =
      Bandit.start_link(
        plug: {__MODULE__.Router, {test, answers}},
        ip: :loopback,
        port: 0,
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    System.put_env("PORTAL_PUSH_RELAY", "http://localhost:#{port}/portal/push")
    ExUnit.Callbacks.on_exit(fn -> System.put_env("PORTAL_PUSH_RELAY", "off") end)
    server
  end

  defmodule Router do
    @moduledoc false
    @behaviour Plug

    def init(opts), do: opts

    def call(%{method: "POST", request_path: "/portal/push"} = conn, {test, answers}) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      json = JSON.decode!(body)
      send(test, {:relay_push, json})
      {status, answer} = Map.get(answers, json["token"], {200, %{ok: true}})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, JSON.encode!(answer))
    end

    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 404, "")
  end
end
