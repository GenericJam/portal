defmodule Portal.PairScreenTest do
  # async: false: the native module is swapped through application env and
  # pairings live in the app-wide secure store.
  use Mob.ScreenCase, async: false

  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Macs
  alias Portal.Machines
  alias Portal.PairScreen
  alias Portal.Test.CollabRelay, as: Relay
  alias Portal.Test.MacHost

  @moduletag :capture_log

  setup do
    Application.put_env(:portal, :native, Portal.Test.FakeNative)
    {_server, port} = Relay.start()
    start_supervised!(Portal.Collab)
    start_supervised!(Machines)
    host = MacHost.new(port, "screen-pair-1", "studio-mac")

    on_exit(fn ->
      Application.delete_env(:portal, :native)
      Macs.delete(host.room)
      MobSecureStore.delete("notify:asked")
    end)

    code = Directory.pair_link(host.pairing.link, "studio-mac", host.pairing.public_key)
    %{port: port, host: host, code: code}
  end

  defp nav(view), do: view.socket.__mob__.nav_action

  # [scan code] → camera permission → scanner → the scanned text.
  defp scan(view, text) do
    view = render_info(view, {:tap, :scan})
    assert_received :requested_camera
    view = render_info(view, {:permission, :camera, :granted})
    assert_received :scanning
    render_info(view, {:scan, :result, %{type: :qr, value: text}})
  end

  defp words(host), do: Directory.check_words(host.pairing.link, host.pairing.public_key)

  test "scan, check the words, confirm with the screen lock: paired, its sessions open", %{
    host: host,
    code: code
  } do
    view = mount_screen(PairScreen)
    assert_renderable(view)
    assert text(view) =~ "Show the pairing code on your computer"

    view = scan(view, code)
    assert_renderable(view)
    shown = text(view)
    assert shown =~ "Code found"
    assert shown =~ "studio-mac"
    assert shown =~ "Check these words match your computer"
    assert shown =~ Enum.join(words(host), " · ")
    assert [_, _, _, _] = words(host)

    # A confirmation nobody asked for pairs nothing.
    view = render_info(view, {:biometric, :success})
    assert Macs.get(host.room) == nil

    view = render_info(view, {:tap, :pair})
    assert_received {:authenticating, "Pair with studio-mac"}
    assert Macs.get(host.room) == nil

    view = render_info(view, {:biometric, :success})
    assert %{"name" => "studio-mac"} = Macs.get(host.room)
    assert {:reset, Portal.MachinesScreen, %{open: "screen-pair-1"}, _} = nav(view)
    MacHost.connected(host)
    assert [%{room: "screen-pair-1"}] = Machines.snapshot()
  end

  test "a cancelled screen lock pairs nothing; no biometrics: a second tap pairs", %{
    host: host,
    code: code
  } do
    view = mount_screen(PairScreen) |> scan(code) |> render_info({:tap, :pair})
    view = render_info(view, {:biometric, :failure})
    assert text(view) =~ "Not confirmed. Tap pair to try again."
    assert Macs.get(host.room) == nil

    view = view |> render_info({:tap, :pair}) |> render_info({:biometric, :not_available})
    assert text(view) =~ "This phone can't confirm with Face ID or a fingerprint."
    assert text(view) =~ "tap pair again to pair without it"
    assert Macs.get(host.room) == nil

    view = render_info(view, {:tap, :pair})
    assert Macs.get(host.room)
    assert {:reset, Portal.MachinesScreen, %{open: "screen-pair-1"}, _} = nav(view)
  end

  test "a code opened by another app starts at the words; cancel goes back to scanning", %{
    host: host
  } do
    view = mount_screen(PairScreen, %{pairing: host.pairing})
    assert text(view) =~ Enum.join(words(host), " · ")

    view = render_info(view, {:tap, :rescan})
    assert text(view) =~ "[scan code]"
    refute text(view) =~ "Code found"
  end

  test "the scanned code brings its relays: shown before pairing, kept with the machine", %{
    host: host
  } do
    code =
      Directory.pair_link(host.pairing.link, "studio-mac", host.pairing.public_key, [
        "wss://relay.example.com"
      ])

    view = mount_screen(PairScreen) |> scan(code)
    assert text(view) =~ "relay localhost · fallback relay.example.com"

    view |> render_info({:tap, :pair}) |> render_info({:biometric, :success})
    assert %{"fallbacks" => ["wss://relay.example.com"]} = Macs.get(host.room)
  end

  test "a collab link scanned here goes to Join; other text and a refused camera are said", %{
    port: port
  } do
    view = mount_screen(PairScreen)
    link = Link.wrap(Relay.link(port, "screen-pair-room", :binary.copy(<<9>>, 32)))
    assert {:push, Portal.JoinScreen, %{link: %Link{}}} = nav(scan(view, link))

    view = scan(view, "https://example.com/")
    assert text(view) =~ "isn't a Portal pairing code"

    view = view |> render_info({:tap, :scan}) |> render_info({:permission, :camera, :denied})
    assert text(view) =~ "allow it in Settings"
    refute_received :scanning

    assert text(render_info(view, {:scan, :cancelled})) =~ "Scan cancelled."
    assert nav(render_info(view, {:tap, :back})) == {:pop}
  end
end
