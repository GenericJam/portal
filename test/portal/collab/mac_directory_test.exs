defmodule Portal.Collab.MacDirectoryTest do
  # The phone's client of a Mac's directory room, with the test as the Mac's
  # `mix portal.host` behind a localhost relay.
  use ExUnit.Case, async: false

  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.MacDirectory
  alias Portal.Collab.Wire
  alias Portal.Test.CollabRelay, as: Relay

  @moduletag :capture_log

  @room "mac-directory-01"
  @key :binary.copy(<<7>>, 32)

  setup do
    {_server, port} = Relay.start()
    start_supervised!(Portal.Collab)
    {:ok, link} = Link.parse(Relay.link(port, @room, @key))
    {public, secret} = Directory.new_keys()
    %{pairing: %{link: link, name: "Studio", public_key: public}, secret: secret, port: port}
  end

  defp host_session do
    %{
      "instanceId" => "abc123",
      "sessionName" => "Fix the parser",
      "cwd" => "/Users/k/app",
      "model" => %{"provider" => "anthropic", "id" => "claude-opus"},
      "busy" => true,
      "inputRequired" => false,
      "participants" => 1,
      "startedAt" => 1_700_000_000_000
    }
  end

  defp sessions_frame(port, secret, at \\ 1_000) do
    {:ok, session_link} =
      Link.parse(Relay.link(port, "session-room-01", :binary.copy(<<8>>, 32)))

    mac = %{name: "Studio", room: @room, secret: secret}
    Directory.sessions_frame(mac, [{host_session(), session_link}], nil, at)
  end

  test "asks for the list on connect; the Mac's answer reaches the subscriber", %{
    pairing: pairing,
    secret: secret,
    port: port
  } do
    {:ok, _pid} = MacDirectory.start(pairing, self())

    assert_receive {:relay_connected, handler, %{path: "/r/" <> @room, role: "guest"}}, 2_000
    assert Relay.receive_frame(@key) == %{"t" => "list", "v" => 1}

    Relay.push(handler, @key, sessions_frame(port, secret))

    assert_receive {:mac_directory, @room, {:ok, listing}}, 2_000

    assert %{
             name: "Studio",
             error: nil,
             sessions: [
               %{
                 id: "abc123",
                 title: "Fix the parser",
                 cwd: "/Users/k/app",
                 model: "anthropic/claude-opus",
                 busy: true,
                 input: false,
                 link: %Link{room_id: "session-room-01"}
               }
             ]
           } = listing
  end

  test "a list not signed by the paired Mac's key, or changed after signing, is ignored", %{
    pairing: pairing,
    secret: secret,
    port: port
  } do
    {:ok, _pid} = MacDirectory.start(pairing, self())
    assert_receive {:relay_connected, handler, _}, 2_000
    assert %{"t" => "list"} = Relay.receive_frame(@key)

    {_other_public, other_secret} = Directory.new_keys()
    Relay.push(handler, @key, sessions_frame(port, other_secret))
    refute_receive {:mac_directory, @room, _}, 200

    signed = sessions_frame(port, secret)
    changed = %{signed | body: String.replace(signed.body, "Studio", "Evil Mac")}
    Relay.push(handler, @key, changed)
    refute_receive {:mac_directory, @room, _}, 200

    Relay.push(handler, @key, signed)
    assert_receive {:mac_directory, @room, {:ok, %{name: "Studio", sessions: [_]}}}, 2_000
  end

  test "an older list, replayed after a newer one, is ignored", %{
    pairing: pairing,
    secret: secret,
    port: port
  } do
    {:ok, _pid} = MacDirectory.start(pairing, self())
    assert_receive {:relay_connected, handler, _}, 2_000
    assert %{"t" => "list"} = Relay.receive_frame(@key)

    Relay.push(handler, @key, sessions_frame(port, secret, 2_000))
    assert_receive {:mac_directory, @room, {:ok, %{at: 2_000}}}, 2_000

    Relay.push(handler, @key, sessions_frame(port, secret, 1_000))
    refute_receive {:mac_directory, @room, _}, 200
  end

  test "resume and new_session send their frames to the Mac", %{pairing: pairing} do
    {:ok, pid} = MacDirectory.start(pairing, self())
    assert_receive {:relay_connected, _handler, _}, 2_000
    assert %{"t" => "list"} = Relay.receive_frame(@key)

    sid = "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b"
    :ok = MacDirectory.resume(pid, sid)
    assert Relay.receive_frame(@key) == %{"t" => "resume", "v" => 1, "sid" => sid}

    :ok = MacDirectory.new_session(pid, sid, "/Users/k/app", "Fix the parser", "pi")

    assert Relay.receive_frame(@key) == %{
             "t" => "new",
             "v" => 1,
             "sid" => sid,
             "cwd" => "/Users/k/app",
             "text" => "Fix the parser",
             "agent" => "pi"
           }
  end

  test "the push token goes to the Mac now and again after every reconnect", %{pairing: pairing} do
    {:ok, pid} = MacDirectory.start(pairing, self(), retry: 100)
    # Before the socket is open: sent once, after the list.
    :ok = MacDirectory.push_token(pid, :android, "fcm-token-1")
    assert_receive {:relay_connected, handler, _}, 2_000
    assert %{"t" => "list"} = Relay.receive_frame(@key)

    push = %{"t" => "push", "v" => 1, "platform" => "android", "token" => "fcm-token-1"}
    assert Relay.receive_frame(@key) == push
    refute_receive {:relay_in, _, _}, 200

    :ok = MacDirectory.push_token(pid, :ios, "apns-token-1")
    assert %{"platform" => "ios"} = Relay.receive_frame(@key)
    push = %{push | "platform" => "ios", "token" => "apns-token-1"}

    Relay.close(handler, 4004)
    assert_receive {:relay_connected, _again, %{path: "/r/" <> @room}}, 2_000
    assert %{"t" => "list"} = Relay.receive_frame(@key)
    assert Relay.receive_frame(@key) == push
  end

  test "a Mac whose host isn't running is offline, and is tried again", %{pairing: pairing} do
    {:ok, _pid} = MacDirectory.start(pairing, self(), retry: 100)
    assert_receive {:relay_connected, handler, _}, 2_000
    assert %{"t" => "list"} = Relay.receive_frame(@key)

    Relay.close(handler, 4004)
    assert_receive {:mac_directory, @room, {:offline, reason}}, 2_000
    assert reason == "the computer isn't sharing its sessions now"
    refute_receive {:mac_directory, @room, {:offline, _}}, 50

    assert_receive {:relay_connected, _again, %{path: "/r/" <> @room}}, 2_000
    assert %{"t" => "list"} = Relay.receive_frame(@key)
  end

  test "a socket that dies without a word: offline, then tried again", %{pairing: pairing} do
    {:ok, pid} = MacDirectory.start(pairing, self(), retry: 100)
    assert_receive {:relay_connected, _handler, _}, 2_000
    assert %{"t" => "list"} = Relay.receive_frame(@key)

    Process.exit(:sys.get_state(pid).socket, :kill)

    assert_receive {:mac_directory, @room, {:offline, "the connection to the computer stopped"}},
                   2_000

    assert_receive {:relay_connected, _again, %{path: "/r/" <> @room}}, 2_000
    assert %{"t" => "list"} = Relay.receive_frame(@key)
  end

  test "stops with its socket when the subscriber goes", %{pairing: pairing} do
    subscriber = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, pid} = MacDirectory.start(pairing, subscriber)
    ref = Process.monitor(pid)
    assert_receive {:relay_connected, handler, _}, 2_000

    Process.exit(subscriber, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    assert_receive {:relay_closed, ^handler}, 2_000
  end

  describe "fallback relays" do
    setup %{pairing: pairing} do
      {_server, fallback} = Relay.start()
      %{pairing: Map.put(pairing, :fallbacks, ["ws://localhost:#{fallback}"]), fallback: fallback}
    end

    # The phone's next frame on one relay connection.
    defp frame_on(handler) do
      receive do
        {:relay_in, ^handler, data} ->
          {:ok, 0, frame} = Wire.decode(data, @key)
          frame
      after
        2_000 -> flunk("no frame from the phone in 2 s")
      end
    end

    @list %{"t" => "list", "v" => 1}
    @push %{"t" => "push", "v" => 1, "platform" => "android", "token" => "fcm-token-1"}

    test "the main relay down: it moves to the fallback, where the list and the token go once",
         %{pairing: pairing, fallback: fallback, secret: secret, port: port} do
      {server, down} = Relay.start()
      :ok = ThousandIsland.stop(server)
      {:ok, main} = Link.parse(Relay.link(down, @room, @key))

      {:ok, pid} =
        MacDirectory.start(%{pairing | link: main}, self(), switch_ms: 300, probe_ms: 60_000)

      :ok = MacDirectory.push_token(pid, :android, "fcm-token-1")
      assert MacDirectory.relay(pid) == {"localhost", false}

      assert_receive {:relay_connected, handler, %{port: ^fallback, path: "/r/" <> @room}}, 3_000
      assert_receive {:mac_directory, @room, {:relay, "localhost", true}}
      assert frame_on(handler) == @list
      assert frame_on(handler) == @push

      Relay.push(handler, @key, sessions_frame(port, secret))
      assert_receive {:mac_directory, @room, {:ok, %{name: "Studio"}}}, 2_000

      # It stays there: nothing more on the fallback, no other relay tried.
      refute_receive {:relay_in, _, _}, 600
      refute_received {:relay_connected, _, _}
      assert MacDirectory.relay(pid) == {"localhost", true}
    end

    test "on a fallback, it moves back once the Mac answers on the main relay again",
         %{pairing: pairing, fallback: fallback, secret: secret, port: port} do
      {:ok, pid} = MacDirectory.start(pairing, self(), switch_ms: 300, probe_ms: 300)
      :ok = MacDirectory.push_token(pid, :android, "fcm-token-1")

      # The Mac isn't on the main relay yet: no answer there.
      assert_receive {:relay_connected, main, %{port: ^port}}, 2_000
      assert frame_on(main) == @list
      assert frame_on(main) == @push

      assert_receive {:relay_connected, on_fallback, %{port: ^fallback}}, 2_000
      assert_receive {:mac_directory, @room, {:relay, "localhost", true}}
      assert frame_on(on_fallback) == @list
      assert frame_on(on_fallback) == @push
      Relay.push(on_fallback, @key, sessions_frame(port, secret, 1_000))
      assert_receive {:mac_directory, @room, {:ok, %{at: 1_000}}}, 2_000

      # The probe asks the main relay for the list, and the Mac answers there.
      assert_receive {:relay_connected, probe, %{port: ^port}}, 2_000
      assert frame_on(probe) == @list
      Relay.push(probe, @key, sessions_frame(port, secret, 2_000))

      assert_receive {:mac_directory, @room, {:relay, "localhost", false}}, 2_000
      assert_receive {:mac_directory, @room, {:ok, %{at: 2_000}}}, 2_000
      assert frame_on(probe) == @push
      assert_receive {:relay_closed, ^on_fallback}, 2_000
      assert MacDirectory.relay(pid) == {"localhost", false}

      # Settled on the main relay: no second list or token, no other socket.
      refute_receive {:relay_in, _, _}, 800
      refute_receive {:relay_connected, _, _}

      :ok = MacDirectory.resume(pid, "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b")
      assert %{"t" => "resume"} = frame_on(probe)
    end
  end
end
