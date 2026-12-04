defmodule Portal.SessionsScreenTest do
  # async: false: pairings and links live in the app-wide secure store.
  use Mob.ScreenCase, async: false

  alias Portal.Collab.Link
  alias Portal.Collab.Macs
  alias Portal.Collab.Store
  alias Portal.Machines
  alias Portal.SessionsScreen
  alias Portal.Test.CollabRelay, as: Relay
  alias Portal.Test.MacHost

  @moduletag :capture_log

  @saved "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb"
  @held "01a18de2-0000-7000-8000-000000000009"

  setup do
    {_server, port} = Relay.start()
    start_supervised!(Portal.Collab)
    start_supervised!(Machines)
    host = MacHost.new(port, "screen-sessions-1", "studio-mac")
    :ok = Machines.pair(host.pairing)

    on_exit(fn ->
      Macs.delete(host.room)
      for r <- ["screen-sessions-live", "screen-sessions-resumed"], do: Store.delete(r)
    end)

    %{port: port, host: MacHost.connected(host)}
  end

  defp until(view, fun) do
    receive do
      {:machines, s} = msg ->
        view = render_info(view, msg)
        if fun.(s), do: view, else: until(view, fun)
    after
      2_000 -> flunk("no such snapshot in 2 s")
    end
  end

  defp listed(view), do: until(view, &match?([%{state: :online}], &1))

  defp stopped(sid, title, extra \\ %{}) do
    Map.merge(
      %{
        sid: sid,
        title: title,
        cwd: "/Users/k/app",
        modified: System.os_time(:millisecond) - 3 * 3_600_000,
        open: false,
        starting: false,
        error: nil
      },
      extra
    )
  end

  defp nav(view), do: view.socket.__mob__.nav_action

  test "Running and Earlier; a live session opens tagged with its machine", %{
    port: port,
    host: host
  } do
    view = mount_screen(SessionsScreen, %{room: host.room})
    link = MacHost.session_link(port, "screen-sessions-live")

    MacHost.list(
      host,
      [{MacHost.entry("a1", "0aaa1111", "api-refactor", input: true), link}],
      1_000,
      stopped: [stopped(@saved, "migrations"), stopped(@held, "docs", %{open: true})]
    )

    view = listed(view)
    assert_renderable(view)
    shown = text(view)
    assert shown =~ "[machines]"
    assert shown =~ "[new session]"
    assert shown =~ "Running"
    assert shown =~ "api-refactor"
    assert shown =~ "needs you"
    assert shown =~ "~/app"
    assert shown =~ "Earlier"
    assert shown =~ "migrations"
    assert shown =~ "~/app · 3h ago"
    assert shown =~ "open on the machine"
    assert shown =~ "Sessions run on studio-mac."
    # Never joined from this phone: nothing to forget.
    refute shown =~ "[forget]"
    # omp's sessions (a host from before agents) carry no agent tag.
    refute Enum.any?(find_all(view, :text), &(&1.props.text in ["omp", "pi"]))

    view = render_info(view, {:tap, {:open, "screen-sessions-live"}})
    assert {:push, Portal.LiveScreen, %{session: pid, machine: "studio-mac"}} = nav(view)
    assert is_pid(pid)
    assert_receive {:relay_connected, _, %{path: "/r/screen-sessions-live", role: "guest"}}, 2_000

    assert {:push, Portal.NewSessionScreen, %{room: "screen-sessions-1"}} =
             nav(render_info(view, {:tap, :new_session}))

    assert nav(render_info(view, {:tap, :back})) == {:pop}
  end

  test "a saved session: a tap asks the machine to start it, then it opens once shared", %{
    port: port,
    host: host
  } do
    view = mount_screen(SessionsScreen, %{room: host.room})
    held = stopped(@held, "docs", %{open: true})
    MacHost.list(host, [], 1_000, stopped: [stopped(@saved, "migrations"), held])
    view = listed(view)

    view = render_info(view, {:tap, {:resume, @held}})
    assert text(view) =~ "It's open in omp on studio-mac. Run /collab there to share it."
    refute_receive {:relay_in, _, _}, 100

    view = render_info(view, {:tap, {:resume, @saved}})
    assert %{"t" => "resume", "v" => 1, "sid" => @saved} = MacHost.frame(host)
    assert text(view) =~ "starting…"

    MacHost.list(host, [], 2_000,
      stopped: [stopped(@saved, "migrations", %{starting: true}), held]
    )

    view = until(view, &match?([%{stopped: [%{starting: true} | _]}], &1))
    assert text(view) =~ "starting…"

    link = MacHost.session_link(port, "screen-sessions-resumed")

    MacHost.list(host, [{MacHost.entry("b1", @saved, "migrations"), link}], 3_000,
      stopped: [held]
    )

    assert_receive {:machines_live, _, @saved, _} = live, 2_000
    view = render_info(view, live)
    assert {:push, Portal.LiveScreen, %{session: pid, machine: "studio-mac"}} = nav(view)
    assert is_pid(pid)
    assert_receive {:relay_connected, _, %{path: "/r/screen-sessions-resumed"}}, 2_000
  end

  test "a failed start says why", %{host: host} do
    view = mount_screen(SessionsScreen, %{room: host.room})
    failed = stopped(@saved, "migrations", %{error: "omp exited"})
    MacHost.list(host, [], 1_000, stopped: [failed])
    view = listed(view)
    assert text(view) =~ "didn't start"
    assert text(view) =~ "omp exited"
  end

  test "a pi session has a small pi tag beside its title; omp's have none", %{
    port: port,
    host: host
  } do
    view = mount_screen(SessionsScreen, %{room: host.room})
    link = MacHost.session_link(port, "screen-sessions-live")
    pi_live = Map.put(MacHost.entry("p1", "0aaa2222", "pi-live"), "agent", "pi")
    pi_new = "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b"

    MacHost.list(
      host,
      [{pi_live, link}, {MacHost.entry("o1", "0aaa1111", "omp-live"), link}],
      1_000,
      stopped: [
        stopped(@saved, "pi-saved", %{agent: "pi"}),
        stopped(@held, "pi-held", %{agent: "pi", open: true})
      ],
      new: [%{sid: pi_new, cwd: "/Users/k/app", starting: true, agent: "pi"}],
      agents: ["omp", "pi"]
    )

    view = listed(view)
    assert_renderable(view)
    texts = view |> find_all(:text) |> Enum.map(& &1.props.text)
    # Running pi-live, the starting new one, and both saved ones.
    assert Enum.count(texts, &(&1 == "pi")) == 4
    refute "omp" in texts

    [row] =
      view
      |> find_all(:row)
      |> Enum.filter(fn r -> Enum.any?(r.children, &(&1.props[:text] == "pi-live")) end)

    assert Enum.map(row.children, & &1.props[:text]) == [nil, "pi", "pi-live", "idle"]

    view = render_info(view, {:tap, {:resume, @held}})
    assert text(view) =~ "It's open in pi on studio-mac: close it there to start it here."
    refute_receive {:relay_in, _, _}, 100
  end

  test "[forget] drops a session the phone joined before", %{port: port, host: host} do
    link = MacHost.session_link(port, "screen-sessions-live")

    :ok =
      Store.put("screen-sessions-live", %{
        "link" => Link.format(link),
        "machine_room" => host.room,
        "machine" => "studio-mac",
        "sid" => "0aaa1111"
      })

    view = mount_screen(SessionsScreen, %{room: host.room})
    MacHost.list(host, [{MacHost.entry("a1", "0aaa1111", "api-refactor"), link}], 1_000)
    view = listed(view)
    assert text(view) =~ "[forget]"

    view = render_info(view, {:tap, {:forget, "screen-sessions-live"}})
    refute text(view) =~ "[forget]"
    assert Store.get("screen-sessions-live") == nil
  end

  test "offline: says so; new session waits for it", %{host: host} do
    view = mount_screen(SessionsScreen, %{room: host.room})
    Relay.close(host.handler, 4004)
    view = until(view, &match?([%{state: :offline}], &1))
    assert text(view) =~ "studio-mac is offline"
    assert text(view) =~ "Is mix portal.host running on it?"

    view = render_info(view, {:tap, :new_session})
    assert nav(view) == nil
    assert text(view) =~ "start a session once it's back"
  end

  test "forget machine asks first, then unpairs it", %{host: host} do
    view = mount_screen(SessionsScreen, %{room: host.room})
    view = render_info(view, {:tap, :forget_machine})
    assert text(view) =~ "Forget studio-mac?"
    assert Macs.get(host.room)

    view = render_info(view, {:tap, :forget_machine_yes})
    assert nav(view) == {:pop}
    assert Macs.get(host.room) == nil
  end

  test "with a joined session in its params, it opens it on top", %{host: host} do
    pid = spawn(fn -> :ok end)
    _view = mount_screen(SessionsScreen, %{room: host.room, session: pid})
    assert_received {:show_live, ^pid} = msg
    view = render_info(mount_screen(SessionsScreen, %{room: host.room}), msg)
    assert {:push, Portal.LiveScreen, %{session: ^pid, machine: "studio-mac"}} = nav(view)
  end

  test "a tapped notification leaves for its session with the machines beneath", %{host: host} do
    pid = spawn(fn -> :ok end)
    route = %{open: host.room, session: pid, machine: "studio-mac"}
    view = render_info(mount_screen(SessionsScreen, %{room: "other-room"}), {:open_route, route})
    assert {:reset, Portal.MachinesScreen, ^route, _} = nav(view)
  end
end
