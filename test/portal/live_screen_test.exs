defmodule Portal.LiveScreenTest do
  # A real Portal.Collab.Session through the localhost relay
  # (Portal.Test.CollabRelay), with the test as the omp host and the screen
  # mounted in the test process: the session's events arrive in the test's
  # mailbox and `settle/2` hands them to the screen.
  use Mob.ScreenCase, async: false

  alias Portal.Collab
  alias Portal.Collab.Session
  alias Portal.Collab.Store
  alias Portal.LiveScreen
  alias Portal.Test.CollabRelay, as: Relay

  @room "room-live-0123456789"
  @key :binary.copy(<<7>>, 32)
  @token :binary.copy(<<9>>, 16)

  setup do
    {_server, port} = Relay.start()
    start_supervised!(Collab)
    on_exit(fn -> Store.delete(@room) end)
    %{port: port}
  end

  defp host_state(extra \\ %{}) do
    Map.merge(
      %{
        "isStreaming" => false,
        "queuedMessageCount" => 0,
        "sessionName" => "Fix the parser",
        "cwd" => "/home/k/code/app",
        "model" => %{"provider" => "anthropic", "id" => "claude-opus"},
        "participants" => [%{"name" => "k", "role" => "host"}]
      },
      extra
    )
  end

  defp started, do: DateTime.to_unix(~U[2026-10-29 10:00:00Z], :millisecond)

  defp entries do
    [
      %{
        "type" => "message",
        "id" => "1",
        "message" => %{"role" => "user", "content" => "fix the parser"}
      },
      %{
        "type" => "message",
        "id" => "2",
        "timestamp" => "2026-10-29T10:00:12Z",
        "message" => %{
          "role" => "assistant",
          "timestamp" => started(),
          "content" => [
            %{"type" => "thinking", "thinking" => "The lexer drops the last token.\nCheck it."},
            %{
              "type" => "toolCall",
              "id" => "c1",
              "name" => "grep",
              "arguments" => %{"pattern" => "eof"}
            },
            %{
              "type" => "toolCall",
              "id" => "c2",
              "name" => "bash",
              "arguments" => %{"command" => "mix test"}
            }
          ]
        }
      },
      result("c1", "lib/lexer.ex:40"),
      result("c2", "3 tests, 0 failures"),
      assistant("5", "The parser is **fixed**.")
    ]
  end

  defp result(id, text),
    do: %{
      "type" => "message",
      "id" => "r" <> id,
      "message" => %{"role" => "toolResult", "toolCallId" => id, "content" => text}
    }

  defp assistant(id, text),
    do: %{
      "type" => "message",
      "id" => id,
      "message" => %{"role" => "assistant", "content" => [%{"type" => "text", "text" => text}]}
    }

  # Joins as the host's guest, loads the snapshot and mounts the screen.
  defp live(port, token) do
    {:ok, pid} = Collab.join(Relay.link(port, @room, @key, token))
    :ok = Session.subscribe(pid)
    assert_receive {:relay_connected, handler, _}, 2_000
    _hello = Relay.receive_frame(@key)
    entries = entries()

    Relay.push(handler, @key, %{
      t: "welcome",
      proto: 3,
      header: %{},
      state: host_state(),
      agents: [],
      entryCount: length(entries)
    })

    Relay.push(handler, @key, %{t: "snapshot-chunk", entries: entries, final: true})
    assert_receive {:collab, @room, %{type: :remote_resync}}, 2_000

    view = mount_screen(LiveScreen, %{session: pid, machine: "studio"})
    {view, pid, handler}
  end

  # Hands the session's events to the screen until `done?` holds.
  defp settle(view, done?, deadline \\ System.monotonic_time(:millisecond) + 2_000) do
    receive do
      {:collab, _, _} = msg -> settle(render_info(view, msg), done?, deadline)
      {:DOWN, _, :process, _, _} = msg -> settle(render_info(view, msg), done?, deadline)
    after
      50 ->
        cond do
          done?.(view) -> view
          System.monotonic_time(:millisecond) > deadline -> flunk("the screen never got there")
          true -> settle(view, done?, deadline)
        end
    end
  end

  defp shows?(text), do: fn view -> text(view) =~ text end

  test "shows the host's transcript folded, with the bar and the status line", %{port: port} do
    {view, _pid, _handler} = live(port, @token)
    assert_renderable(view)
    shown = text(view)

    assert shown =~ "Fix the parser"
    assert shown =~ "studio · ~/code/app · live"
    assert shown =~ "› fix the parser"
    assert shown =~ "thinking The lexer drops the last token. 12s"
    refute shown =~ "Check it."
    assert shown =~ "2 tool calls grep, bash"
    refute shown =~ "└ lib/lexer.ex:40"
    assert shown =~ "The parser is fixed."
    assert shown =~ "[expand all]"
    assert shown =~ "~/code/app anthropic/claude-opus"

    assert find(view, :scroll, anchor: "bottom")
    assert find(view, :column, id: "2:0")
    assert find(view, :text_field, placeholder: "steer or follow up", padding: 4)
    assert shown =~ "[send]"
    refute shown =~ "[stop]"
    refute shown =~ "[attach]"
  end

  test "chunks open and close, and stay open as the host streams on", %{port: port} do
    {view, _pid, handler} = live(port, @token)

    view = render_info(view, {:tap, {:chunk, "2:0"}})
    assert text(view) =~ "Check it."

    Relay.push(handler, @key, %{t: "state", state: host_state(%{"isStreaming" => true})})

    Relay.push(handler, @key, %{
      t: "event",
      event: %{
        type: "tool_execution_start",
        toolCallId: "c9",
        toolName: "bash",
        args: %{command: "mix compile"}
      }
    })

    view = settle(view, shows?("└ running · 0s"))
    assert text(view) =~ "bash mix compile"
    assert text(view) =~ "[stop]"

    Relay.push(handler, @key, %{
      t: "event",
      event: %{type: "tool_execution_end", toolCallId: "c9", toolName: "bash"}
    })

    Relay.push(handler, @key, %{
      t: "event",
      event: %{
        type: "message_update",
        message: %{
          "role" => "assistant",
          "content" => [%{"type" => "text", "text" => "All green"}]
        }
      }
    })

    view = settle(view, shows?("All green"))
    refute text(view) =~ "running ·"

    Relay.push(handler, @key, %{t: "entry", entry: assistant("6", "All green now.")})
    view = settle(view, shows?("All green now."))
    # Opened before the new entries, still open.
    assert text(view) =~ "Check it."

    view = render_info(view, {:tap, :toggle_all})
    shown = text(view)
    assert shown =~ "[collapse all]"
    assert shown =~ "grep eof"
    assert shown =~ "└ lib/lexer.ex:40"
    assert shown =~ "└ 3 tests, 0 failures"

    view = render_info(view, {:tap, :toggle_all})
    refute text(view) =~ "Check it."
    refute text(view) =~ "└ lib/lexer.ex:40"
    assert text(view) =~ "[expand all]"
  end

  test "sends the draft and stops the run", %{port: port} do
    {view, _pid, handler} = live(port, @token)

    view =
      view |> render_info({:change, :draft, "  and the docs  "}) |> render_info({:tap, :send})

    assert Relay.receive_frame(@key) == %{"t" => "prompt", "text" => "and the docs"}
    assert assigns(view).draft == ""

    # Nothing to send: nothing goes out.
    view = render_info(view, {:submit, :draft})
    refute_receive {:relay_in, _, _}, 100

    Relay.push(handler, @key, %{t: "state", state: host_state(%{"isStreaming" => true})})
    view = settle(view, shows?("[stop]"))
    render_info(view, {:tap, :stop})
    assert Relay.receive_frame(@key) == %{"t" => "abort"}
  end

  test "a prompt that can't go says so on a line", %{port: port} do
    {view, _pid, handler} = live(port, @token)

    Relay.close(handler, 1011)
    view = settle(view, shows?("reconnecting…"))

    view = view |> render_info({:change, :draft, "hi"}) |> render_info({:tap, :send})
    assert text(view) =~ "couldn't send: not connected to the host"
    assert assigns(view).draft == "hi"
  end

  test "answers the host's select and editor questions in a sheet", %{port: port} do
    {view, _pid, handler} = live(port, @token)

    Relay.push(handler, @key, %{
      t: "ui-request",
      request: %{
        reqId: 7,
        kind: "select",
        title: "Which tests?",
        options: ["unit", %{label: "all", description: "slow"}]
      }
    })

    view = settle(view, &find(&1, :sheet))
    shown = text(view)
    assert shown =~ "The host asks"
    assert shown =~ "Which tests?"
    assert shown =~ "○ unit"
    assert shown =~ "all slow"
    assert shown =~ "└ waiting for you"

    view = render_info(view, {:tap, {:answer, 7}})
    assert text(view) =~ "pick one first"

    view = view |> render_info({:tap, {:option, 7, 1}})
    assert text(view) =~ "◉ all"
    view = render_info(view, {:tap, {:answer, 7}})
    assert %{"t" => "ui-response", "reqId" => 7, "value" => "all"} = Relay.receive_frame(@key)

    view = settle(view, &(find(&1, :sheet) == nil))
    refute text(view) =~ "waiting for you"

    Relay.push(handler, @key, %{
      t: "ui-request",
      request: %{reqId: 8, kind: "editor", title: "Notes"}
    })

    view = settle(view, &find(&1, :sheet))
    assert find(view, :text_field, lines: 5)

    # Swiped away: the transcript offers it again.
    view = render_info(view, {:dismiss, :ask})
    refute find(view, :sheet)
    assert text(view) =~ "└ waiting for you [answer]"
    view = render_info(view, {:tap, {:reopen, 8}})

    view =
      view |> render_info({:change, :editor, "be brief"}) |> render_info({:tap, {:answer, 8}})

    assert %{"reqId" => 8, "value" => "be brief"} = Relay.receive_frame(@key)

    Relay.push(handler, @key, %{t: "ui-request", request: %{reqId: 9, kind: "editor", title: ""}})
    view = settle(view, shows?("Write an answer"))
    render_info(view, {:tap, {:not_now, 9}})
    frame = Relay.receive_frame(@key)
    assert %{"t" => "ui-response", "reqId" => 9} = frame
    refute Map.has_key?(frame, "value")
  end

  test "a view-only link watches: no composer, no sheet", %{port: port} do
    {view, _pid, handler} = live(port, nil)

    shown = text(view)
    assert shown =~ "studio · ~/code/app · view only"
    assert shown =~ "view only: this link can watch the session but not prompt it"
    refute find(view, :text_field)
    refute shown =~ "[send]"

    Relay.push(handler, @key, %{
      t: "ui-request",
      request: %{reqId: 3, kind: "select", options: ["a"]}
    })

    view = settle(view, shows?("└ the host is waiting for an answer"))
    refute find(view, :sheet)
  end

  test "an ended session shows why and leaves", %{port: port} do
    {view, _pid, handler} = live(port, @token)

    Relay.push(handler, @key, %{t: "bye", reason: "stopped sharing"})
    view = settle(view, shows?("ended · host: stopped sharing"))
    assert text(view) =~ "studio · ~/code/app · ended"
    refute find(view, :text_field)

    view = render_info(view, {:tap, :leave})
    assert navigated_to(view) == {:pop}
  end

  test "the session process going away ends the screen", %{port: port} do
    {view, pid, _handler} = live(port, @token)
    Process.exit(pid, :kill)
    view = settle(view, shows?("ended · the session stopped"))
    assert text(view) =~ "studio · ~/code/app · ended"
    refute find(view, :text_field)
  end

  test "leave leaves the room and pops back", %{port: port} do
    {view, pid, _handler} = live(port, @token)
    view = render_info(view, {:tap, :leave})
    assert navigated_to(view) == {:pop}
    assert %{phase: :ended, reason: "you left the session"} = Session.info(pid)
  end
end
