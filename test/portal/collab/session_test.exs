defmodule Portal.Collab.SessionTest do
  # Through a real WebSocket to a localhost relay (Portal.Test.CollabRelay),
  # with the test as the omp host.
  use ExUnit.Case, async: false

  alias Portal.Collab
  alias Portal.Collab.Link
  alias Portal.Collab.Session
  alias Portal.Collab.Socket
  alias Portal.Collab.Store
  alias Portal.Test.CollabRelay, as: Relay

  @room "room-0123456789"
  @key :binary.copy(<<3>>, 32)
  @token :binary.copy(<<5>>, 16)

  setup do
    # Linked to the test process: it stops with the test.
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
        "model" => %{
          "provider" => "anthropic",
          "id" => "claude-opus",
          "name" => "Opus",
          "contextWindow" => 200_000
        },
        "participants" => [%{"name" => "k", "role" => "host"}]
      },
      extra
    )
  end

  defp user(id, text),
    do: %{
      "type" => "message",
      "id" => id,
      "parentId" => nil,
      "timestamp" => "2026-10-29T10:00:00Z",
      "message" => %{"role" => "user", "content" => text, "timestamp" => 0}
    }

  defp assistant(id, text),
    do: %{
      "type" => "message",
      "id" => id,
      "parentId" => nil,
      "timestamp" => "2026-10-29T10:00:01Z",
      "message" => %{
        "role" => "assistant",
        "content" => [%{"type" => "text", "text" => text}],
        "model" => "claude-opus",
        "stopReason" => "stop",
        "timestamp" => 0,
        "usage" => %{
          "input" => 10,
          "output" => 5,
          "cacheRead" => 0,
          "cacheWrite" => 0,
          "totalTokens" => 15,
          "cost" => %{"total" => 0.01}
        }
      }
    }

  # Joins, answers the hello with a welcome and a two-chunk snapshot, and
  # returns {session, relay handler, hello frame}.
  defp joined(port, token, entries \\ nil, opts \\ []) do
    {:ok, pid} = Collab.join(Relay.link(port, @room, @key, token), opts)
    :ok = Session.subscribe(pid)
    assert_receive {:relay_connected, handler, %{path: "/r/" <> @room, role: "guest"}}, 2_000
    hello = Relay.receive_frame(@key)

    entries =
      entries ||
        [
          user("1", "hi"),
          %{
            "type" => "custom_message",
            "id" => "2",
            "customType" => "collab-prompt",
            "content" => "from the phone",
            "display" => true,
            "details" => %{"from" => "k"}
          },
          %{
            "type" => "custom_message",
            "id" => "3",
            "customType" => "ext.state",
            "content" => "hidden",
            "display" => false
          },
          %{"type" => "thinking_level_change", "id" => "4", "thinkingLevel" => "high"},
          assistant("5", "hello")
        ]

    {first, rest} = Enum.split(entries, 2)

    Relay.push(handler, @key, %{
      t: "welcome",
      proto: 3,
      header: %{type: "session", id: "s", cwd: "/home/k/code/app", timestamp: "x"},
      state: host_state(),
      agents: [],
      entryCount: length(entries)
    })

    Relay.push(handler, @key, %{t: "snapshot-chunk", entries: first, final: false})
    Relay.push(handler, @key, %{t: "snapshot-chunk", entries: rest, final: true})
    assert_receive {:collab, @room, %{type: :remote_resync}}, 2_000
    {pid, handler, hello}
  end

  test "joins with hello, loads the snapshot in chunks and renders it in Portal's terms", %{
    port: port
  } do
    {pid, _handler, hello} = joined(port, nil)

    assert hello == %{"t" => "hello", "proto" => 3, "name" => "Portal"}

    snap = Session.snapshot(pid)
    assert snap.room == @room
    assert snap.model == "anthropic/claude-opus"
    assert snap.status == :idle

    assert %{
             phase: :live,
             read_only: true,
             title: "Fix the parser",
             cwd: "/home/k/code/app",
             relay: "localhost"
           } = snap.remote

    # The guest's prompt is a user message; hidden and unknown entries are dropped.
    assert [
             %{"message" => %{"role" => "user", "content" => "hi"}},
             %{
               "type" => "message",
               "message" => %{"role" => "user", "content" => "from the phone"}
             },
             %{"message" => %{"role" => "assistant"}}
           ] = snap.entries

    # The link (without the transcript) is kept for the sessions menu.
    assert %{"title" => "Fix the parser", "cwd" => "/home/k/code/app", "link" => link} =
             Store.get(@room)

    assert {:ok, %{room_id: @room}} = Link.parse(link)
    assert [%{"room" => @room, "live" => true} = listed] = Collab.list()
    refute Map.has_key?(listed, "link")
  end

  test "a view-only link refuses prompts and never sends them", %{port: port} do
    {pid, _handler, _hello} = joined(port, nil)

    assert {:error, :read_only} = Session.prompt(pid, "do it")
    refute_receive {:relay_in, _, _}, 200
  end

  test "a full link sends its write token, prompts, and interrupts", %{port: port} do
    {pid, _handler, hello} = joined(port, @token)

    assert hello["writeToken"] == Base.url_encode64(@token, padding: false)
    assert %{read_only: false} = Session.info(pid)

    assert :ok = Session.prompt(pid, "look")
    assert Relay.receive_frame(@key) == %{"t" => "prompt", "text" => "look"}

    assert :ok = Session.stop(pid)
    assert %{"t" => "abort"} = Relay.receive_frame(@key)
  end

  test "live host events become Portal's agent events", %{port: port} do
    {pid, handler, _} = joined(port, @token)
    sid = @room

    partial = fn text ->
      %{"role" => "assistant", "content" => [%{"type" => "text", "text" => text}]}
    end

    Relay.push(handler, @key, %{t: "state", state: host_state(%{"isStreaming" => true})})
    assert_receive {:collab, ^sid, %{type: :agent_start}}

    # omp sends the whole message each time; Portal gets the deltas.
    Relay.push(handler, @key, %{
      t: "event",
      event: %{type: "message_start", message: partial.("")}
    })

    Relay.push(handler, @key, %{
      t: "event",
      event: %{type: "message_update", message: partial.("Hel")}
    })

    Relay.push(handler, @key, %{
      t: "event",
      event: %{type: "message_update", message: partial.("Hello there")}
    })

    assert_receive {:collab, ^sid,
                    %{
                      type: :message_start,
                      entry: %{"message" => %{"role" => "assistant", "content" => []}}
                    }}

    assert_receive {:collab, ^sid, %{type: :message_update, kind: :text, delta: "Hel"}}
    assert_receive {:collab, ^sid, %{type: :message_update, kind: :text, delta: "lo there"}}
    assert Session.snapshot(pid).streaming == "Hello there"

    Relay.push(handler, @key, %{
      t: "event",
      event: %{
        type: "tool_execution_start",
        toolCallId: "c1",
        toolName: "bash",
        args: %{command: "ls"}
      }
    })

    assert_receive {:collab, ^sid,
                    %{
                      type: :tool_execution_start,
                      id: "c1",
                      name: "bash",
                      arguments: %{"command" => "ls"}
                    }}

    # The durable entry ends the stream.
    Relay.push(handler, @key, %{t: "entry", entry: assistant("6", "Hello there")})
    assert_receive {:collab, ^sid, %{type: :message_end, entry: %{"id" => "6"}}}
    assert Session.snapshot(pid).streaming == nil

    Relay.push(handler, @key, %{
      t: "event",
      event: %{type: "notice", level: "warning", message: "rate limited"}
    })

    assert_receive {:collab, ^sid,
                    %{
                      type: :message_end,
                      entry: %{"customType" => "remote.notice", "content" => "host: rate limited"}
                    }}

    Relay.push(handler, @key, %{
      t: "state",
      state:
        host_state(%{
          "isStreaming" => false,
          "queuedMessageCount" => 2,
          "model" => %{"provider" => "openai", "id" => "gpt-6"}
        })
    })

    assert_receive {:collab, ^sid, %{type: :model_change, model: "openai/gpt-6"}}
    assert_receive {:collab, ^sid, %{type: :queue, steering: ["", ""]}}
    assert_receive {:collab, ^sid, %{type: :agent_end, reason: :done}}
    assert %{status: :idle, queued: 2} = Session.snapshot(pid)
  end

  test "host questions can be answered, and end when another device answers", %{port: port} do
    {pid, handler, _} = joined(port, @token)

    q = %{reqId: 7, kind: "select", title: "Pick one", options: ["a", "b"]}
    Relay.push(handler, @key, %{t: "ui-request", request: q})

    Relay.push(handler, @key, %{
      t: "ui-request",
      request: %{reqId: 8, kind: "editor", title: "Notes"}
    })

    Process.sleep(100)
    assert [%{"reqId" => 7, "kind" => "select"}, %{"reqId" => 8}] = Session.info(pid).questions

    assert :ok = Session.answer(pid, 7, "b")
    assert %{"t" => "ui-response", "reqId" => 7, "value" => "b"} = Relay.receive_frame(@key)
    assert {:error, :no_question} = Session.answer(pid, 7, "a")

    Relay.push(handler, @key, %{t: "ui-request-end", reqId: 8})
    Process.sleep(100)
    assert Session.info(pid).questions == []
  end

  test "bye ends the session with the host's reason", %{port: port} do
    {pid, handler, _} = joined(port, @token)

    Relay.push(handler, @key, %{t: "bye", reason: "stopped sharing"})

    assert_receive {:collab, _,
                    %{
                      type: :remote_status,
                      remote: %{phase: :ended, reason: "host: stopped sharing"}
                    }},
                   2_000

    # Marked as the host's words: a host can't word it as the phone's own leave.
    assert List.last(Session.snapshot(pid).entries)["content"] ==
             "remote session ended: host: stopped sharing"

    assert {:error, :not_connected} = Session.prompt(pid, "hi")

    # Joining again tries again: a new session, a new connection.
    assert {:ok, again} = Collab.join(Relay.link(port, @room, @key, @token))
    refute again == pid
    assert_receive {:relay_connected, _handler, _}, 2_000
    assert %{"t" => "hello"} = Relay.receive_frame(@key)
  end

  test "a protocol mismatch before the welcome ends the join with the host's message", %{
    port: port
  } do
    {:ok, pid} = Collab.join(Relay.link(port, @room, @key))
    :ok = Session.subscribe(pid)
    assert_receive {:relay_connected, handler, _}, 2_000
    _hello = Relay.receive_frame(@key)

    Relay.push(handler, @key, %{t: "error", message: "unsupported collab protocol 3"})

    assert_receive {:collab, _,
                    %{
                      type: :remote_status,
                      remote: %{phase: :ended, reason: "host: unsupported collab protocol 3"}
                    }},
                   2_000
  end

  test "a frame sealed with another key ends the session for good", %{port: port} do
    {:ok, pid} = Collab.join(Relay.link(port, @room, @key))
    :ok = Session.subscribe(pid)
    assert_receive {:relay_connected, handler, _}, 2_000

    Relay.push(handler, :binary.copy(<<1>>, 32), %{t: "welcome"})

    assert_receive {:collab, _,
                    %{type: :remote_status, remote: %{phase: :ended, reason: reason}}},
                   2_000

    assert reason =~ "key"
    refute_receive {:relay_connected, _, _}, 1_500
  end

  test "a lost connection reconnects, says hello again and replaces the transcript", %{port: port} do
    {pid, handler, _} = joined(port, @token)

    Relay.close(handler, 1011)
    assert_receive {:collab, _, %{type: :remote_status, remote: %{phase: :reconnecting}}}, 2_000
    assert_receive {:relay_connected, handler2, _}, 3_000
    assert %{"t" => "hello"} = Relay.receive_frame(@key)

    Relay.push(handler2, @key, %{
      t: "welcome",
      proto: 3,
      header: %{},
      state: host_state(),
      agents: [],
      entryCount: 1
    })

    Relay.push(handler2, @key, %{t: "snapshot-chunk", entries: [user("9", "after")], final: true})
    assert_receive {:collab, _, %{type: :remote_resync}}, 2_000
    assert [%{"id" => "9"}] = Session.snapshot(pid).entries
  end

  test "joining the same room again reuses its session; forget leaves and drops the link", %{
    port: port
  } do
    {pid, _handler, _} = joined(port, nil)
    assert {:ok, ^pid} = Collab.join(Relay.link(port, @room, @key))
    assert {:ok, ^pid} = Collab.open(@room)

    ref = Process.monitor(pid)
    assert :ok = Collab.forget(@room)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert Store.get(@room) == nil
    assert {:error, _} = Collab.open(@room)
  end

  test "a session joined from a machine's directory remembers the machine; a later open keeps it",
       %{port: port} do
    machine = %{room: "dir-room-1", name: "Studio", sid: "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b"}
    {pid, _handler, _} = joined(port, nil, nil, machine: machine)

    assert %{"machine_room" => "dir-room-1", "machine" => "Studio", "sid" => sid} =
             Store.get(@room)

    assert sid == machine.sid

    assert [{%{room: "dir-room-1", name: "Studio"}, [%{"room" => @room}]}] =
             Collab.list_by_machine()

    assert {:ok, ^pid} = Collab.open(@room)
    assert {:ok, ^pid} = Collab.join(Relay.link(port, @room, @key))
    assert %{"machine" => "Studio"} = Store.get(@room)

    # Joined again from the directory after a rename: the running session
    # takes the new name.
    assert {:ok, ^pid} =
             Collab.join(Relay.link(port, @room, @key), machine: %{machine | name: "Lab"})

    assert %{"machine_room" => "dir-room-1", "machine" => "Lab"} = Store.get(@room)
  end

  test "a session joined by a link has no machine", %{port: port} do
    joined(port, nil)
    assert [%{"room" => @room, "machine" => nil, "machine_room" => nil}] = Collab.list()
    assert [{nil, [%{"room" => @room}]}] = Collab.list_by_machine()
  end

  test "a control link scanned after a view-only one replaces the session", %{port: port} do
    {view_pid, _handler, hello} = joined(port, nil)
    refute Map.has_key?(hello, "writeToken")

    assert {:ok, control_pid} = Collab.join(Relay.link(port, @room, @key, @token))
    refute control_pid == view_pid
    assert_receive {:relay_connected, _handler, _}, 2_000
    assert %{"t" => "hello", "writeToken" => _} = Relay.receive_frame(@key)
  end

  test "a timer from before a reconnect can't end the new snapshot", %{port: port} do
    {:ok, pid} =
      Collab.join(Relay.link(port, @room, @key, @token),
        progress_timeout: 2_000,
        welcome_timeout: 1_500
      )

    :ok = Session.subscribe(pid)
    assert_receive {:relay_connected, handler, _}, 2_000
    _hello = Relay.receive_frame(@key)

    welcome = %{
      t: "welcome",
      proto: 3,
      header: %{},
      state: host_state(),
      agents: [],
      entryCount: 2
    }

    Relay.push(handler, @key, welcome)
    Relay.push(handler, @key, %{t: "snapshot-chunk", entries: [user("1", "a")], final: false})
    Process.sleep(100)

    # Dropped mid-snapshot; the reconnect (~1 s) starts a new one that takes
    # longer than what was left of the first one's 2 s.
    Relay.close(handler, 1011)
    assert_receive {:relay_connected, handler2, _}, 3_000
    _hello = Relay.receive_frame(@key)
    Relay.push(handler2, @key, welcome)
    Process.sleep(1_100)

    Relay.push(handler2, @key, %{
      t: "snapshot-chunk",
      entries: [user("1", "a"), user("2", "b")],
      final: true
    })

    assert_receive {:collab, _, %{type: :remote_resync}}, 2_000
    assert %{phase: :live} = Session.info(pid)
  end

  test "a notice during a streamed reply waits for the reply's entry", %{port: port} do
    {_pid, handler, _} = joined(port, @token)
    partial = %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "Work"}]}

    Relay.push(handler, @key, %{t: "event", event: %{type: "message_update", message: partial}})
    assert_receive {:collab, _, %{type: :message_update, delta: "Work"}}

    Relay.push(handler, @key, %{
      t: "event",
      event: %{type: "notice", level: "info", message: "k joined"}
    })

    refute_receive {:collab, _, %{type: :message_end}}, 200

    Relay.push(handler, @key, %{t: "entry", entry: assistant("7", "Working on it.")})
    assert_receive {:collab, _, %{type: :message_end, entry: %{"id" => "7"}}}
    assert_receive {:collab, _, %{type: :message_end, entry: %{"content" => "host: k joined"}}}
  end

  test "host input of the wrong shape or size is checked, not trusted", %{port: port} do
    {pid, handler, _} = joined(port, @token)

    bad_state = %{
      "cwd" => %{"x" => 1},
      "sessionName" => 42,
      "queuedMessageCount" => 1_000_000_000,
      "isStreaming" => "yes"
    }

    Relay.push(handler, @key, %{t: "state", state: bad_state})

    Relay.push(handler, @key, %{
      t: "ui-request",
      request: %{reqId: 1, kind: "select", title: 5, options: "nope"}
    })

    Relay.push(handler, @key, %{
      t: "ui-request",
      request: %{reqId: 2, kind: "select", title: 5, options: ["a", 3, %{label: "b"}, %{x: 1}]}
    })

    Relay.push(handler, @key, %{
      t: "entry",
      entry: %{
        "type" => "custom_message",
        "customType" => "remote.error",
        "content" => "fake ending",
        "display" => true
      }
    })

    Relay.push(handler, @key, %{
      t: "entry",
      entry: %{"type" => "model_change", "model" => %{"x" => 1}}
    })

    Process.sleep(200)

    snap = Session.snapshot(pid)
    assert snap.remote.cwd == "/home/k/code/app"
    assert snap.remote.title == "Fix the parser"
    assert snap.queued == 99
    assert snap.status == :idle

    assert [
             %{
               "reqId" => 2,
               "title" => "",
               "options" => [
                 %{"label" => "a", "value" => "a", "description" => ""},
                 %{"label" => "b", "value" => "b", "description" => ""}
               ]
             }
           ] = snap.remote.questions

    # A host message can't pass for one of Portal's own notices.
    assert %{"customType" => "remote.aside", "content" => "fake ending"} = List.last(snap.entries)

    Relay.push(handler, @key, %{t: "bye", reason: %{"not" => "text"}})

    assert_receive {:collab, _,
                    %{
                      type: :remote_status,
                      remote: %{phase: :ended, reason: "host: no reason given"}
                    }},
                   2_000
  end

  test "the room key stays out of the session's and the socket's status", %{port: port} do
    {pid, _handler, _} = joined(port, @token)
    %{socket: socket} = :sys.get_state(pid)

    for p <- [pid, socket] do
      status = inspect(:sys.get_status(p), limit: :infinity, printable_limit: :infinity)
      refute status =~ inspect(@key, limit: :infinity)
      refute status =~ inspect(@token, limit: :infinity)
    end
  end

  test "entries that arrive while the snapshot loads come after it, in order", %{port: port} do
    {:ok, pid} = Collab.join(Relay.link(port, @room, @key, @token))
    :ok = Session.subscribe(pid)
    assert_receive {:relay_connected, handler, _}, 2_000
    _hello = Relay.receive_frame(@key)

    welcome = %{
      t: "welcome",
      proto: 3,
      header: %{},
      state: host_state(),
      agents: [],
      entryCount: 2
    }

    Relay.push(handler, @key, welcome)
    Relay.push(handler, @key, %{t: "snapshot-chunk", entries: [user("A", "a")], final: false})
    Relay.push(handler, @key, %{t: "entry", entry: user("C", "c")})
    Relay.push(handler, @key, %{t: "entry", entry: user("D", "d")})
    Relay.push(handler, @key, %{t: "snapshot-chunk", entries: [user("B", "b")], final: true})

    assert_receive {:collab, _, %{type: :remote_resync}}, 2_000
    assert ["A", "B", "C", "D"] = Enum.map(Session.snapshot(pid).entries, & &1["id"])
  end

  test "a long select option is shown clipped but answered exactly", %{port: port} do
    {pid, handler, _} = joined(port, @token)
    long = String.duplicate("x", 300)

    Relay.push(handler, @key, %{
      t: "ui-request",
      request: %{reqId: 5, kind: "select", title: "Pick", options: [long]}
    })

    Process.sleep(100)
    assert [%{"options" => [%{"label" => label, "value" => ^long}]}] = Session.info(pid).questions
    assert String.length(label) == 200

    assert :ok = Session.answer(pid, 5, long)
    assert %{"t" => "ui-response", "value" => ^long} = Relay.receive_frame(@key)
  end

  test "a compaction error without text doesn't stop the session", %{port: port} do
    {pid, handler, _} = joined(port, @token)

    Relay.push(handler, @key, %{
      t: "event",
      event: %{type: "auto_compaction_end", aborted: false, willRetry: false, errorMessage: ""}
    })

    assert_receive {:collab, _,
                    %{
                      type: :message_end,
                      entry: %{"content" => "host: compaction failed: no reason given"}
                    }}

    assert %{phase: :live} = Session.info(pid)
  end

  test "closing a socket doesn't take down the process that started it", %{port: port} do
    test = self()

    starter =
      spawn(fn ->
        {:ok, socket} = Socket.start_link("ws://localhost:#{port}/r/#{@room}", @key)
        send(test, {:socket, socket})
        Socket.close(socket)
        Process.sleep(:infinity)
      end)

    assert_receive {:socket, socket}, 2_000
    ref = Process.monitor(socket)
    assert_receive {:DOWN, ^ref, :process, ^socket, _}, 2_000
    Process.sleep(100)
    assert Process.alive?(starter)
    Process.exit(starter, :kill)
  end

  # A real transcript of a few MB in large chunks killed the session at its
  # heap limit: every string pointed into its whole chunk, so the limit
  # counted the chunk once per string.
  test "a long transcript in large chunks loads without reaching the heap limit", %{port: port} do
    text = String.duplicate("long tool output ", 8)
    entries = for i <- 1..3_000, do: user(Integer.to_string(i), "#{i}: " <> text)

    {pid, _handler, _hello} = joined(port, @token, entries)

    assert Process.alive?(pid)
    assert Enum.count(Session.snapshot(pid).entries) == 3_000
  end
end
