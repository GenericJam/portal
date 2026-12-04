defmodule Portal.MachinesTest do
  # async: false: pairings and links live in the app-wide secure store.
  use ExUnit.Case, async: false

  alias Portal.Collab.Directory
  alias Portal.Collab.Macs
  alias Portal.Machines
  alias Portal.Test.CollabRelay, as: Relay
  alias Portal.Test.MacHost

  @moduletag :capture_log

  setup do
    {_server, port} = Relay.start()
    start_supervised!(Portal.Collab)
    start_supervised!(Machines)

    studio = MacHost.new(port, "machines-studio-1", "studio-mac")
    laptop = MacHost.new(port, "machines-laptop-1", "Work-laptop")
    on_exit(fn -> for r <- [studio.room, laptop.room], do: Macs.delete(r) end)
    %{port: port, studio: studio, laptop: laptop}
  end

  defp until(fun) do
    receive do
      {:machines, snapshot} -> if fun.(snapshot), do: snapshot, else: until(fun)
    after
      2_000 -> flunk("no such snapshot in 2 s")
    end
  end

  defp machine(snapshot, room), do: Enum.find(snapshot, &(&1.room == room))

  test "two machines connected at once: each listed, online and offline on its own", %{
    port: port,
    studio: studio,
    laptop: laptop
  } do
    assert Machines.subscribe() == []

    :ok = Machines.pair(studio.pairing)
    studio = MacHost.connected(studio)
    :ok = Machines.pair(laptop.pairing)
    laptop = MacHost.connected(laptop)

    link = MacHost.session_link(port, "machines-session-1")
    MacHost.list(studio, [{MacHost.entry("a1", nil, "api-refactor", busy: true), link}], 1_000)

    MacHost.list(laptop, [], 1_000, folders: [%{path: "/Users/k/site", used: 5}])

    snapshot =
      until(fn s -> Enum.all?(s, &(&1.state == :online)) and match?([_, _], s) end)

    # By name, whatever the case.
    assert [%{name: "studio-mac"}, %{name: "Work-laptop"}] = snapshot
    assert [%{title: "api-refactor", busy: true}] = machine(snapshot, studio.room).sessions
    assert [%{path: "/Users/k/site"}] = machine(snapshot, laptop.room).folders
    assert Machines.snapshot() == snapshot

    Relay.close(laptop.handler, 4004)
    snapshot = until(&(machine(&1, laptop.room).state == :offline))
    assert machine(snapshot, laptop.room).reason =~ "isn't sharing its sessions"
    assert machine(snapshot, studio.room).state == :online
    assert {:error, "Work-laptop is offline" <> _} = Machines.resume(laptop.room, "0abc1234")

    Machines.forget(laptop.room)
    assert [%{name: "studio-mac"}] = until(&match?([_], &1))
    assert Macs.get(laptop.room) == nil
    assert Macs.get(studio.room)
  end

  test "resume and a new session go to their own machine; the caller hears when it is live", %{
    port: port,
    studio: studio,
    laptop: laptop
  } do
    :ok = Macs.put(studio.pairing)
    :ok = Macs.put(laptop.pairing)
    # Paired before it started: both connect from the saved pairings.
    stop_supervised!(Machines)
    start_supervised!(Machines)
    Machines.subscribe()

    hosts =
      for _ <- 1..2 do
        assert_receive {:relay_connected, handler, %{path: "/r/" <> room}}, 2_000
        host = if room == studio.room, do: studio, else: laptop
        host = %{host | handler: handler}
        assert %{"t" => "list"} = MacHost.frame(host)
        host
      end

    studio = Enum.find(hosts, &(&1.room == studio.room))
    laptop = Enum.find(hosts, &(&1.room == laptop.room))
    saved = "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb"

    stopped = %{
      sid: saved,
      title: "Fix the parser",
      cwd: "/x",
      modified: 1,
      open: false,
      starting: false,
      error: nil
    }

    MacHost.list(studio, [], 1_000, stopped: [stopped])
    MacHost.list(laptop, [], 1_000, folders: [%{path: "/Users/k/site", used: 5}])
    until(fn s -> match?([_, _], s) and Enum.all?(s, &(&1.state == :online)) end)

    :ok = Machines.resume(studio.room, saved)
    assert %{"t" => "resume", "sid" => ^saved} = MacHost.frame(studio)

    assert {:ok, sid} =
             Machines.new_session(laptop.room, "/Users/k/site", "  fix the tests ", "omp")

    assert Directory.sid?(sid)
    assert sid =~ ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

    assert %{
             "t" => "new",
             "v" => 1,
             "sid" => ^sid,
             "cwd" => "/Users/k/site",
             "text" => "fix the tests",
             "agent" => "omp"
           } =
             MacHost.frame(laptop)

    refute_receive {:relay_in, _, _}, 100

    new_link = MacHost.session_link(port, "machines-session-2")

    MacHost.list(laptop, [{MacHost.entry("b1", sid, nil), new_link}], 2_000,
      new: [%{sid: sid, cwd: "/Users/k/site", starting: false, error: nil}]
    )

    assert_receive {:machines_live, room, ^sid, %{link: ^new_link}}, 2_000
    assert room == laptop.room

    # Once only.
    MacHost.list(laptop, [{MacHost.entry("b1", sid, nil), new_link}], 3_000)
    refute_receive {:machines_live, _, _, _}, 200

    resumed = MacHost.session_link(port, "machines-session-3")
    MacHost.list(studio, [{MacHost.entry("c1", saved, "Fix the parser"), resumed}], 2_000)
    assert_receive {:machines_live, _, ^saved, %{link: ^resumed}}, 2_000
  end

  describe "notifications" do
    setup %{studio: studio, laptop: laptop} do
      stop_supervised!(Machines)
      Application.put_env(:portal, :native, Portal.Test.FakeNative)
      Application.put_env(:portal, :fake_native_to, self())
      Application.put_env(:portal, :fake_screen, self())
      forget_notify()

      on_exit(fn ->
        for key <- [:native, :fake_native_to, :fake_screen, :fake_notification_status],
            do: Application.delete_env(:portal, key)

        forget_notify()
      end)

      start_supervised!({Machines, directory: [retry: 100]})
      %{studio: studio, laptop: laptop}
    end

    defp forget_notify,
      do: for(k <- ["notify:asked", "notify:push"], do: MobSecureStore.delete(k))

    defp restart do
      stop_supervised!(Machines)
      start_supervised!({Machines, directory: [retry: 100]})
    end

    defp notice(id, kind \\ "done", sid \\ "0abc1234-0001"),
      do: %{id: id, sid: sid, kind: kind, title: "api-refactor", body: "finished", at: 1}

    test "asks for the permission once, after a machine is paired, then registers", %{
      studio: studio
    } do
      Machines.prompt_notifications()
      refute_receive {:requested_notifications, _}, 100

      :ok = Machines.pair(studio.pairing)
      machines = Process.whereis(Machines)
      assert_receive {:requested_notifications, ^machines}
      refute_received {:registering_push, _}

      Machines.prompt_notifications()
      refute_receive {:requested_notifications, _}, 100

      send(machines, {:permission, :notifications, :granted})
      assert_receive {:registering_push, ^machines}

      # Never on a later start; registered at once when granted.
      Application.put_env(:portal, :fake_notification_status, :denied)
      restart()
      Machines.prompt_notifications()
      refute_receive {:requested_notifications, _}, 100
      refute_received {:registering_push, _}

      Application.put_env(:portal, :fake_notification_status, :granted)
      restart()
      assert_receive {:registering_push, _}
      refute_received {:requested_notifications, _}
    end

    test "the push token goes to every machine, again on a reconnect and after a restart", %{
      studio: studio,
      laptop: laptop
    } do
      :ok = Machines.pair(studio.pairing)
      studio = MacHost.connected(studio)
      :ok = Machines.pair(laptop.pairing)
      laptop = MacHost.connected(laptop)

      send(Machines, {:push_token, :android, "fcm-token-1"})
      push = %{"t" => "push", "v" => 1, "platform" => "android", "token" => "fcm-token-1"}
      assert MacHost.frame(studio) == push
      assert MacHost.frame(laptop) == push

      # The same token again isn't sent again.
      send(Machines, {:push_token, :android, "fcm-token-1"})
      refute_receive {:relay_in, _, _}, 100

      Relay.close(studio.handler, 4004)
      studio = MacHost.connected(%{studio | handler: nil})
      assert MacHost.frame(studio) == push

      # Kept on the phone: a restart sends it before any new token.
      restart()

      for _ <- 1..2 do
        assert_receive {:relay_connected, handler, %{path: "/r/" <> room}}, 2_000
        host = if room == studio.room, do: studio, else: laptop
        host = %{host | handler: handler}
        assert %{"t" => "list"} = MacHost.frame(host)
        assert MacHost.frame(host) == push
      end
    end

    test "a new notice shows once, the first listing's don't, nor ones the machine pushes", %{
      studio: studio
    } do
      :ok = Machines.pair(studio.pairing)
      studio = MacHost.connected(studio)
      room = studio.room

      MacHost.list(studio, [], 1_000, notices: [notice("n1")])
      MacHost.list(studio, [], 1_001, notices: [notice("n1"), notice("n2", "input")])

      assert_receive {:scheduled, opts}, 2_000

      assert opts == [
               id: "notice-n2",
               title: "api-refactor",
               body: "finished · studio-mac",
               delay_seconds: 0,
               data: %{
                 "machine" => room,
                 "sid" => "0abc1234-0001",
                 "kind" => "input",
                 "notice" => "n2"
               }
             ]

      MacHost.list(studio, [], 1_002, notices: [notice("n1"), notice("n2", "input")])
      MacHost.list(studio, [], 1_003, notices: [notice("n2", "input"), notice("n3")])
      assert_receive {:scheduled, [id: "notice-n3"] ++ _}, 2_000

      # Pushed by the machine: this phone has a token for a platform it sends to.
      send(Machines, {:push_token, :android, "fcm-token-1"})
      MacHost.list(studio, [], 1_004, push: ["android"], notices: [notice("n4")])
      MacHost.list(studio, [], 1_005, push: ["ios"], notices: [notice("n4"), notice("n5")])
      assert_receive {:scheduled, [id: "notice-n5"] ++ _}, 2_000

      # A reconnect doesn't show them again.
      Relay.close(studio.handler, 4004)
      studio = MacHost.connected(%{studio | handler: nil})
      MacHost.list(studio, [], 1_006, notices: [notice("n5"), notice("n6", "agent", nil)])
      assert_receive {:scheduled, [id: "notice-n6"] ++ _ = opts}, 2_000
      assert opts[:data]["sid"] == nil
      refute_receive {:scheduled, _}, 100
    end

    test "a tap opens its session when it is live, else the machine's sessions", %{
      port: port,
      studio: studio
    } do
      :ok = Machines.pair(studio.pairing)
      studio = MacHost.connected(studio)
      room = studio.room
      link = MacHost.session_link(port, "machines-notify-session")
      MacHost.list(studio, [{MacHost.entry("a1", "0abc1234-0001", "api-refactor"), link}], 1_000)
      Machines.subscribe()
      until(&match?([%{state: :online}], &1))

      tap = fn data -> {:notification, %{presentation: :tap, source: :local, data: data}} end

      send(Machines, tap.(%{machine: room, sid: "0abc1234-0001", kind: "done", notice: "n1"}))
      assert_receive {:open_route, %{open: ^room, session: pid, machine: "studio-mac"}}, 2_000
      assert Process.alive?(pid)

      send(Machines, tap.(%{machine: room, sid: "0abc1234-0002"}))
      assert_receive {:open_route, route}, 2_000
      assert route == %{open: room}

      # Another machine, or none: nothing.
      send(Machines, tap.(%{machine: "machines-unknown", sid: "0abc1234-0001"}))
      send(Machines, tap.(%{}))
      refute_receive {:open_route, _}, 100

      # Right after a start the tap waits for the machine's listing.
      restart()
      Machines.open_notice(%{"machine" => room, "sid" => "0abc1234-0001"})
      refute_receive {:open_route, _}, 100
      assert_receive {:relay_connected, handler, %{path: "/r/" <> ^room}}, 2_000
      studio = %{studio | handler: handler}
      assert %{"t" => "list"} = MacHost.frame(studio)
      MacHost.list(studio, [{MacHost.entry("a1", "0abc1234-0001", "api-refactor"), link}], 2_000)
      assert_receive {:open_route, %{open: ^room, session: _}}, 2_000
    end
  end
end
