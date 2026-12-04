defmodule Portal.Test.MacHost do
  @moduledoc """
  Plays a paired machine's `mix portal.host` on the test relay
  (`Portal.Test.CollabRelay`): its pairing, the guest connection to its
  directory room, the frames the phone sends there, and signed listings.
  Several can run at once; each is told apart by its relay handler.
  """

  import ExUnit.Assertions

  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Wire
  alias Portal.Test.CollabRelay, as: Relay

  @doc "A machine named `name` with directory room `room` on the relay at `port`."
  def new(port, room, name) do
    key = :crypto.hash(:sha256, room)
    {:ok, link} = Link.parse(Relay.link(port, room, key))
    {public, secret} = Directory.new_keys()

    %{
      room: room,
      name: name,
      key: key,
      mac: %{name: name, room: room, secret: secret},
      pairing: %{link: link, name: name, public_key: public},
      handler: nil
    }
  end

  @doc "Waits for the phone to connect to the machine's room and ask for its list."
  def connected(host) do
    path = "/r/" <> host.room
    assert_receive {:relay_connected, handler, %{path: ^path}}, 2_000
    host = %{host | handler: handler}
    assert %{"t" => "list"} = frame(host)
    host
  end

  @doc "The phone's next frame in this machine's room."
  def frame(%{handler: handler, key: key}) do
    receive do
      {:relay_in, ^handler, data} ->
        {:ok, 0, frame} = Wire.decode(data, key)
        frame
    after
      2_000 -> flunk("no frame from the phone in 2 s")
    end
  end

  @doc """
  Sends the machine's signed list: `sessions` as `{host_entry, link}`,
  `extra` its `stopped`, `folders` and `new`.
  """
  def list(host, sessions, at, extra \\ []) do
    Relay.push(
      host.handler,
      host.key,
      Directory.sessions_frame(host.mac, sessions, nil, at, extra)
    )
  end

  @doc "A shared session's control link on the relay at `port`, and its room key."
  def session_link(port, room) do
    key = :crypto.hash(:sha256, "session" <> room)
    {:ok, link} = Link.parse(Relay.link(port, room, key, :binary.copy(<<6>>, 16)))
    link
  end

  @doc "An `omp collab list` entry."
  def entry(id, sid, title, opts \\ []) do
    %{
      "instanceId" => id,
      "sessionId" => sid,
      "sessionName" => title,
      "cwd" => Keyword.get(opts, :cwd, "/Users/k/app"),
      "busy" => Keyword.get(opts, :busy, false),
      "inputRequired" => Keyword.get(opts, :input, false)
    }
  end
end
