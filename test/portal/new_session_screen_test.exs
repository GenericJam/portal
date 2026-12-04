defmodule Portal.NewSessionScreenTest do
  # async: false: pairings and links live in the app-wide secure store.
  use Mob.ScreenCase, async: false

  alias Portal.Collab.Macs
  alias Portal.Collab.Store
  alias Portal.Machines
  alias Portal.NewSessionScreen
  alias Portal.Test.CollabRelay, as: Relay
  alias Portal.Test.MacHost

  @moduletag :capture_log

  @folders [%{path: "/Users/k/billing", used: 2}, %{path: "/Users/k/site", used: 1}]

  setup do
    {_server, port} = Relay.start()
    start_supervised!(Portal.Collab)
    start_supervised!(Machines)
    host = MacHost.new(port, "screen-new-1", "studio-mac")
    :ok = Machines.pair(host.pairing)

    on_exit(fn ->
      Macs.delete(host.room)
      Store.delete("screen-new-session")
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

  defp nav(view), do: view.socket.__mob__.nav_action

  test "pick a folder, write a first message, start: it opens once the machine shares it", %{
    port: port,
    host: host
  } do
    view = mount_screen(NewSessionScreen, %{room: host.room})
    MacHost.list(host, [], 1_000, folders: @folders)
    view = until(view, &match?([%{state: :online}], &1))
    assert_renderable(view)

    shown = text(view)
    assert shown =~ "Starts on"
    assert shown =~ "studio-mac"
    assert shown =~ "~/billing"
    assert shown =~ "~/site"
    assert shown =~ "First message, optional"
    refute shown =~ "browse other folders"
    # A machine that starts omp alone offers no agent to pick.
    refute shown =~ "Agent"
    # The newest folder is picked to start with.
    assert assigns(view).cwd == "/Users/k/billing"

    view =
      view
      |> render_info({:tap, {:folder, "/Users/k/site"}})
      |> render_info({:change, :first, "fix the flaky test"})
      |> render_info({:tap, :start})

    assert %{
             "t" => "new",
             "v" => 1,
             "sid" => sid,
             "cwd" => "/Users/k/site",
             "text" => "fix the flaky test",
             "agent" => "omp"
           } = MacHost.frame(host)

    assert text(view) =~ "Starting in ~/site…"

    link = MacHost.session_link(port, "screen-new-session")

    MacHost.list(host, [{MacHost.entry("n1", sid, nil, cwd: "/Users/k/site"), link}], 2_000,
      folders: @folders
    )

    assert_receive {:machines_live, _, ^sid, _} = live, 2_000
    view = render_info(view, live)

    assert {:reset, Portal.MachinesScreen, %{open: "screen-new-1", session: pid}, _} = nav(view)
    assert is_pid(pid)
    assert_receive {:relay_connected, _, %{path: "/r/screen-new-session"}}, 2_000
  end

  test "a start the machine couldn't do says why and can be tried again", %{host: host} do
    view = mount_screen(NewSessionScreen, %{room: host.room})
    MacHost.list(host, [], 1_000, folders: @folders)
    view = until(view, &match?([%{state: :online}], &1))

    view = render_info(view, {:tap, :start})
    assert %{"t" => "new", "sid" => sid, "text" => ""} = MacHost.frame(host)

    MacHost.list(host, [], 2_000,
      folders: @folders,
      new: [%{sid: sid, cwd: "/Users/k/billing", starting: false, error: "omp isn't installed"}]
    )

    view = until(view, &match?([%{new: [_]}], &1))
    assert text(view) =~ "It didn't start."
    assert text(view) =~ "omp isn't installed"

    view = render_info(view, {:tap, :again})
    assert text(view) =~ "[start session]"
  end

  test "no recent folders: says so, and nothing starts", %{host: host} do
    view = mount_screen(NewSessionScreen, %{room: host.room})
    MacHost.list(host, [], 1_000)
    view = until(view, &match?([%{state: :online}], &1))
    assert text(view) =~ "studio-mac hasn't sent any recent folders."

    view = render_info(view, {:tap, :start})
    assert text(view) =~ "Pick a folder first."
    refute_receive {:relay_in, _, _}, 100
  end

  test "a machine that starts omp and pi offers both, omp first; pi starts pi", %{host: host} do
    view = mount_screen(NewSessionScreen, %{room: host.room})
    MacHost.list(host, [], 1_000, folders: @folders, agents: ["omp", "pi"])
    view = until(view, &match?([%{state: :online, agents: ["omp", "pi"]}], &1))
    assert_renderable(view)

    shown = text(view)
    assert shown =~ "Agent"
    assert assigns(view).agent == "omp"
    texts = view |> find_all(:text) |> Enum.map(& &1.props.text)
    assert "omp" in texts and "pi" in texts

    view = view |> render_info({:tap, {:agent, "pi"}}) |> render_info({:tap, :start})
    assert %{"t" => "new", "agent" => "pi", "cwd" => "/Users/k/billing"} = MacHost.frame(host)
    assert text(view) =~ "Starting pi in ~/billing…"

    # Once started, a list without pi doesn't change what is starting.
    MacHost.list(host, [], 2_000, folders: @folders)
    view = until(view, &match?([%{agents: ["omp"]}], &1))
    assert text(view) =~ "Starting pi in ~/billing…"
  end

  test "an agent the machine doesn't offer can't be picked", %{host: host} do
    view = mount_screen(NewSessionScreen, %{room: host.room})
    MacHost.list(host, [], 1_000, folders: @folders, agents: ["omp", "pi"])
    view = until(view, &match?([%{state: :online}], &1))

    view = render_info(view, {:tap, {:agent, "claude"}})
    assert assigns(view).agent == "omp"

    # The machine stops offering pi after it was picked: back to omp.
    view = render_info(view, {:tap, {:agent, "pi"}})
    MacHost.list(host, [], 2_000, folders: @folders)
    view = until(view, &match?([%{agents: ["omp"]}], &1))
    assert assigns(view).agent == "omp"
    refute text(view) =~ "Agent"
  end
end
