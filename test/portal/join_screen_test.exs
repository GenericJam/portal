defmodule Portal.JoinScreenTest do
  # async: false: pairings and links live in the app-wide secure store.
  use Mob.ScreenCase, async: false

  alias Portal.Collab.Link
  alias Portal.Collab.Macs
  alias Portal.Collab.Store
  alias Portal.JoinScreen
  alias Portal.Machines
  alias Portal.Test.CollabRelay, as: Relay
  alias Portal.Test.MacHost

  @moduletag :capture_log

  @key :binary.copy(<<9>>, 32)
  @token :binary.copy(<<1>>, 16)

  setup do
    {_server, port} = Relay.start()
    start_supervised!(Portal.Collab)
    start_supervised!(Machines)
    on_exit(fn -> for r <- ["screen-join-1", "screen-join-2"], do: Store.delete(r) end)
    %{port: port}
  end

  defp nav(view), do: view.socket.__mob__.nav_action

  test "a full link: where it leads, the warning, and nothing connects before join", %{
    port: port
  } do
    {:ok, link} = Link.parse(Relay.link(port, "screen-join-1", @key, @token))
    view = mount_screen(JoinScreen, %{link: link})
    assert_renderable(view)

    shown = text(view)
    assert shown =~ "Join this session?"
    assert shown =~ "Nothing connects until you tap join. Check that this is your own computer."
    assert shown =~ "relay"
    assert shown =~ "localhost"
    assert shown =~ "can prompt"
    assert shown =~ "This link can run commands"
    assert shown =~ "Whoever holds it can prompt the agent on your computer"
    refute_receive {:relay_connected, _, _}, 200

    view = render_info(view, {:tap, :join})

    assert {:reset, Portal.MachinesScreen, %{session: pid, machine: nil}, _} = nav(view)
    assert is_pid(pid)
    assert_receive {:relay_connected, _, %{path: "/r/screen-join-1", role: "guest"}}, 2_000
  end

  test "a view-only link: no warning; cancel joins nothing", %{port: port} do
    {:ok, link} = Link.parse(Relay.link(port, "screen-join-1", @key))
    view = mount_screen(JoinScreen, %{link: link})
    shown = text(view)
    assert shown =~ "view only"
    refute shown =~ "can prompt"
    refute shown =~ "This link can run commands"

    assert nav(render_info(view, {:tap, :back})) == {:pop}
    refute_receive {:relay_connected, _, _}, 200
  end

  test "a link to a paired machine's session: named, and joined with that machine", %{
    port: port
  } do
    host = MacHost.new(port, "screen-join-mac", "studio-mac")
    on_exit(fn -> Macs.delete(host.room) end)
    :ok = Machines.pair(host.pairing)
    host = MacHost.connected(host)
    link = MacHost.session_link(port, "screen-join-2")

    Machines.subscribe()
    MacHost.list(host, [{MacHost.entry("a1", "0aaa1111", "api-refactor"), link}], 1_000)
    assert_receive {:machines, [%{state: :online}]}, 2_000

    view = mount_screen(JoinScreen, %{link: link})
    shown = text(view)
    assert shown =~ "Join api-refactor?"
    assert shown =~ "studio-mac"
    assert shown =~ "~/app"

    view = render_info(view, {:tap, :join})

    assert {:reset, Portal.MachinesScreen, %{open: "screen-join-mac", session: pid}, _} =
             nav(view)

    assert is_pid(pid)
  end
end
