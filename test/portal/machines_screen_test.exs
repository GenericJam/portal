defmodule Portal.MachinesScreenTest do
  # async: false: pairings, links and the native module are app-wide.
  use Mob.ScreenCase, async: false

  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Macs
  alias Portal.Collab.Store
  alias Portal.Machines
  alias Portal.MachinesScreen
  alias Portal.Test.CollabRelay, as: Relay
  alias Portal.Test.MacHost

  @moduletag :capture_log

  setup do
    Application.put_env(:portal, :native, Portal.Test.FakeNative)
    {_server, port} = Relay.start()
    start_supervised!(Portal.Collab)
    start_supervised!(Machines)
    host = MacHost.new(port, "screen-machines-1", "studio-mac")

    on_exit(fn ->
      Application.delete_env(:portal, :native)
      Application.delete_env(:portal, :fake_native_to)
      Application.delete_env(:portal, :fake_screen)
      Macs.delete(host.room)
      Store.delete("screen-linked-1")
      MobSecureStore.delete("notify:asked")
    end)

    %{port: port, host: host}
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

  test "no machines yet: says how to pair; [pair] opens pairing" do
    view = mount_screen(MachinesScreen)
    assert_renderable(view)
    assert text(view) =~ "Your machines"
    assert text(view) =~ "No machines yet. On your computer, install Portal's plugin in omp or pi"
    assert text(view) =~ "The agent and its files stay on the machine."
    refute text(view) =~ "Joined by link"

    assert {:push, Portal.PairScreen, %{}} = nav(render_info(view, {:tap, :pair}))
  end

  test "a paired machine shows online with its sessions; a tap opens them", %{
    port: port,
    host: host
  } do
    :ok = Machines.pair(host.pairing)
    view = mount_screen(MachinesScreen)
    assert text(view) =~ "studio-mac"
    assert text(view) =~ "connecting…"

    host = MacHost.connected(host)
    link = MacHost.session_link(port, "screen-machines-session")

    MacHost.list(
      host,
      [
        {MacHost.entry("a1", nil, "api-refactor", busy: true), link},
        {MacHost.entry("a2", nil, "docs"), MacHost.session_link(port, "screen-machines-s2")}
      ],
      1_000
    )

    view = until(view, &match?([%{state: :online}], &1))
    assert_renderable(view)
    shown = text(view)
    assert shown =~ "online"
    assert shown =~ "2 sessions · 1 running"

    assert {:push, Portal.SessionsScreen, %{room: "screen-machines-1"}} =
             nav(render_info(view, {:tap, {:machine, host.room}}))

    Relay.close(host.handler, 4004)
    view = until(view, &match?([%{state: :offline}], &1))
    assert text(view) =~ "offline"
    assert text(view) =~ "last seen just now"
  end

  test "a machine reached through a fallback relay says so in its status", %{
    port: port,
    host: host
  } do
    stop_supervised!(Machines)
    start_supervised!({Machines, directory: [switch_ms: 200, probe_ms: 60_000]})
    {server, down} = Relay.start()
    :ok = ThousandIsland.stop(server)
    {:ok, main} = Link.parse(Relay.link(down, host.room, host.key))
    pairing = Map.put(%{host.pairing | link: main}, :fallbacks, ["ws://localhost:#{port}"])

    :ok = Machines.pair(pairing)
    view = mount_screen(MachinesScreen)
    host = MacHost.connected(host)
    MacHost.list(host, [], 1_000)

    view = until(view, &match?([%{state: :online, via: "localhost"}], &1))
    assert text(view) =~ "online · via localhost"
  end

  test "sessions joined by a link of no paired machine form their own group", %{port: port} do
    :ok =
      Store.put("screen-linked-1", %{
        "link" => Link.format(MacHost.session_link(port, "screen-linked-1")),
        "title" => "Fix the parser",
        "cwd" => "/Users/k/app",
        "relay" => "localhost"
      })

    view = mount_screen(MachinesScreen)
    assert_renderable(view)
    assert text(view) =~ "Joined by link"
    assert text(view) =~ "Fix the parser"
    assert text(view) =~ "~/app · localhost"

    view = render_info(view, {:tap, {:linked, "screen-linked-1"}})
    assert {:push, Portal.LiveScreen, %{session: pid, machine: nil}} = nav(view)
    assert is_pid(pid)
    assert_receive {:relay_connected, _, %{path: "/r/screen-linked-1"}}, 2_000

    view = render_info(view, {:tap, {:forget_linked, "screen-linked-1"}})
    refute text(view) =~ "Fix the parser"
    assert Store.get("screen-linked-1") == nil
  end

  test "join by link: a pasted or typed link goes to Join, a pairing code to Pair", %{
    port: port,
    host: host
  } do
    collab = Link.wrap(Relay.link(port, "screen-joined-1", :binary.copy(<<9>>, 32)))
    view = mount_screen(MachinesScreen) |> render_info({:tap, :join_by_link})
    assert_renderable(view)
    assert text(view) =~ "Nothing connects until you confirm"

    view = view |> render_info({:change, :link, collab}) |> render_info({:tap, :open_link})
    assert {:push, Portal.JoinScreen, %{link: %Link{room_id: "screen-joined-1"}}} = nav(view)
    refute_receive {:relay_connected, _, _}, 100

    view = mount_screen(MachinesScreen) |> render_info({:tap, :join_by_link})
    assert text(render_info(view, {:tap, :paste})) =~ "The clipboard is empty."

    Process.put(:fake_paste, {:ok, collab})
    assert {:push, Portal.JoinScreen, _} = nav(render_info(view, {:tap, :paste}))

    code = Directory.pair_link(host.pairing.link, "studio-mac", host.pairing.public_key)
    view = mount_screen(MachinesScreen)

    assert {:push, Portal.PairScreen, %{pairing: %{name: "studio-mac"}}} =
             nav(render_info(view, {:link, %{url: code, source: :running}}))

    view = render_info(view, {:link, %{url: "https://example.com/", source: :running}})
    assert text(view) =~ "isn't a Portal pairing code or an omp collab link"
  end

  test "after a pairing or a join, it opens the machine, then the session" do
    pid = spawn(fn -> :ok end)
    _view = mount_screen(MachinesScreen, %{open: "room-1", session: pid})
    assert_received {:route, %{open: "room-1", session: ^pid}} = route
    view = render_info(mount_screen(MachinesScreen), route)
    assert {:push, Portal.SessionsScreen, %{room: "room-1", session: ^pid}} = nav(view)

    route = {:route, %{session: pid, machine: nil}}
    view = render_info(mount_screen(MachinesScreen), route)
    assert {:push, Portal.LiveScreen, %{session: ^pid, machine: nil}} = nav(view)
  end

  test "with a machine paired it asks for notifications once; a tap opens the machine", %{
    host: host
  } do
    MobSecureStore.delete("notify:asked")
    Application.put_env(:portal, :fake_native_to, self())
    Application.put_env(:portal, :fake_screen, self())
    _view = mount_screen(MachinesScreen)
    refute_receive {:requested_notifications, _}, 100

    :ok = Machines.pair(host.pairing)
    assert_receive {:requested_notifications, _}
    view = mount_screen(MachinesScreen)
    refute_receive {:requested_notifications, _}, 100

    host = MacHost.connected(host)
    MacHost.list(host, [], 1_000)
    view = until(view, &match?([%{state: :online}], &1))

    # A tap that launched the app arrives here: Portal.Machines opens it.
    tap = %{presentation: :tap, source: :push, data: %{machine: host.room, sid: "0abc1234"}}
    view = render_info(view, {:notification, tap})
    assert_receive {:open_route, route}, 2_000
    assert route == %{open: host.room}

    room = host.room

    assert {:reset, MachinesScreen, %{open: ^room}, _} =
             nav(render_info(view, {:open_route, route}))

    pid = spawn(fn -> :ok end)
    route = %{open: room, session: pid, machine: "studio-mac"}

    assert {:reset, MachinesScreen, ^route, _} =
             nav(render_info(mount_screen(MachinesScreen), {:open_route, route}))
  end

  defp nav(view), do: view.socket.__mob__.nav_action
end
