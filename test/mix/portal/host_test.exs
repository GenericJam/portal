defmodule Mix.Portal.HostTest do
  # Through a real WebSocket to a localhost relay (Portal.Test.CollabRelay),
  # with the test as the relay and the phone, and a stand-in omp.
  # async: false: the environment is global.
  use ExUnit.Case, async: false

  alias Mix.Portal.Host
  alias Mix.Portal.Push
  alias Mix.Portal.Rex
  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Wire
  alias Portal.Test.CollabRelay, as: Relay

  @moduletag :tmp_dir
  @moduletag :capture_log

  # The push sender the host uses in these tests: it tells the test about
  # each push and answers what `answers` says for its token (`:ok` else).
  defmodule FakePush do
    @moduledoc false
    def available, do: Application.get_env(:portal, :fake_push).available

    def send(token, platform, payload) do
      fake = Application.get_env(:portal, :fake_push)
      Kernel.send(fake.pid, {:fake_push, token, platform, payload})
      Map.get(fake.answers, token, :ok)
    end
  end

  @room "dir-room-0123456789"
  @key :binary.copy(<<4>>, 32)
  @session_key :binary.copy(<<2>>, 32)
  @token :binary.copy(<<8>>, 16)

  setup %{tmp_dir: tmp} do
    {_server, port} = Relay.start()
    System.put_env("PORTAL_OMP", fake_omp(tmp))
    System.put_env("PORTAL_REX", fake_rex(tmp))
    System.put_env("PORTAL_OMP_SESSIONS", Path.join(tmp, "sessions"))
    # Push tokens, credentials and the notify spool stay in the test's dir.
    System.put_env("PORTAL_HOST_CONFIG", Path.join([tmp, "conf", "mac_host.json"]))
    System.put_env("PORTAL_PUSH_DIR", Path.join(tmp, "push"))
    System.put_env("PORTAL_NOTIFY_DIR", Path.join(tmp, "notify"))
    # The relay comes from the options and the config only.
    System.delete_env("PORTAL_RELAY")
    System.delete_env("PORTAL_RELAY_FALLBACK")

    on_exit(fn ->
      for name <- [
            "PORTAL_OMP",
            "PORTAL_REX",
            "PORTAL_OMP_SESSIONS",
            "PORTAL_HOST_CONFIG",
            "PORTAL_PUSH_DIR",
            "PORTAL_NOTIFY_DIR",
            "PORTAL_RELAY",
            "PORTAL_RELAY_FALLBACK"
          ],
          do: System.delete_env(name)
    end)

    set_hosts(tmp, [host("aaa", "Fix the parser")])
    link = %Link{ws_url: "ws://localhost:#{port}/r/#{@room}", room_id: @room, key: @key}
    {public_key, secret} = Directory.new_keys()
    %{config: %{link: link, name: "Studio", public_key: public_key, secret: secret}}
  end

  # A stand-in `omp`: `collab list` answers `list.json` (or fails while a
  # `fail` file exists), `collab link <id>` a control link for room
  # `room-<id>-12345` (and fails for the id `bad`), `session lease` holds
  # the ids in `held.json` (none without it). Each call goes to `calls`.
  defp fake_omp(tmp) do
    secret = Base.url_encode64(@session_key <> @token, padding: false)

    script = """
    #!/bin/sh
    dir="$(dirname "$0")"
    echo "$@" >> "$dir/calls"
    if [ "$1" = "session" ]; then
      if [ -f "$dir/held.json" ]; then cat "$dir/held.json"; else echo '{"held":[],"unknown":[]}'; fi
      exit 0
    fi
    if [ "$2" = "list" ]; then
      if [ -f "$dir/fail" ]; then echo "omp: the daemon is down"; exit 2; fi
      cat "$dir/list.json"
      exit 0
    fi
    if [ "$3" = "bad" ]; then echo "no such session"; exit 1; fi
    echo "{\\"version\\":1,\\"instanceId\\":\\"$3\\",\\"access\\":\\"control\\",\\"url\\":\\"https://my.omp.sh/#room-$3-12345.#{secret}\\"}"
    """

    path = Path.join(tmp, "omp")
    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end

  # A stand-in `rex`: `ls` answers `rex_ls.json` (no sessions without it),
  # anything else a created session; every call fails while a `rex_fail`
  # file exists. Each call goes to `rex_calls`, one line of words each.
  defp fake_rex(tmp) do
    script = """
    #!/bin/sh
    dir="$(dirname "$0")"
    echo "$@" >> "$dir/rex_calls"
    if [ -f "$dir/rex_fail" ]; then echo "Error: no Rex server is running"; exit 1; fi
    if [ "$2" = "ls" ]; then
      if [ -f "$dir/rex_ls.json" ]; then cat "$dir/rex_ls.json"; else echo '{"sessions":[]}'; fi
      exit 0
    fi
    echo '{"session_id":"session:new"}'
    """

    path = Path.join(tmp, "rex")
    File.write!(path, script)
    File.chmod!(path, 0o755)
    path
  end

  # A saved omp session file under `sessions/<project>/`, modified at
  # `mtime` (posix seconds): the title slot (`title: ""` for none), the
  # header, then a user message when `first` is given.
  defp saved_session(tmp, sid, opts) do
    dir = Path.join([tmp, "sessions", Keyword.get(opts, :project, "-proj")])
    File.mkdir_p!(dir)
    path = Path.join(dir, "2026-12-01T00-00-00-000Z_#{sid}.jsonl")
    first = opts[:first]

    message = %{
      type: "message",
      message: %{role: "user", content: [%{type: "text", text: first}]}
    }

    lines =
      [
        %{type: "title", v: 1, title: Keyword.get(opts, :title, ""), updatedAt: "x", pad: "   "},
        %{type: "session", version: 3, id: sid, timestamp: "x", cwd: opts[:cwd]},
        %{type: "model_change", model: "anthropic/claude"}
      ] ++ if(first, do: [message], else: [])

    File.write!(path, Enum.map_join(lines, "\n", &JSON.encode!/1) <> "\n")
    File.touch!(path, opts[:mtime])
    path
  end

  defp rex_calls(tmp) do
    case File.read(Path.join(tmp, "rex_calls")) do
      {:ok, calls} -> String.split(calls, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp guest_resumes(relay, peer, sid),
    do: Relay.push_raw(relay, [{:binary, Wire.encode(Directory.resume_frame(sid), @key, peer)}])

  defp guest_starts(relay, peer, sid, cwd, text, agent \\ "omp") do
    frame = Directory.new_frame(sid, cwd, text, agent)
    Relay.push_raw(relay, [{:binary, Wire.encode(frame, @key, peer)}])
  end

  defp set_hosts(tmp, hosts),
    do: File.write!(Path.join(tmp, "list.json"), JSON.encode!(%{version: 1, hosts: hosts}))

  defp host(id, name),
    do: %{
      "instanceId" => id,
      "generation" => 1,
      "sessionName" => name,
      "cwd" => "/Users/k/code/#{id}",
      "model" => %{"provider" => "anthropic", "id" => "claude-opus"},
      "busy" => false,
      "participants" => 1
    }

  defp start_host(config, opts \\ []) do
    host = start_supervised!({Host, Keyword.merge([config: config, poll_ms: 50], opts)})
    assert_receive {:relay_connected, relay, %{path: "/r/" <> @room, role: role}}, 2_000
    {host, relay, role}
  end

  defp guest_joins(relay, peer),
    do: Relay.push_raw(relay, [{:text, JSON.encode!(%{t: "peer-joined", peer: peer})}])

  defp guest_asks(relay, peer, key \\ @key),
    do: Relay.push_raw(relay, [{:binary, Wire.encode(Directory.list_frame(), key, peer)}])

  # A list the host sent, taken only when signed with the config's key for
  # its room.
  defp listing(config) do
    {:ok, listing} =
      Directory.parse_sessions(Relay.receive_frame(@key), config.public_key, @room)

    listing
  end

  defp omp_calls(tmp) do
    case File.read(Path.join(tmp, "calls")) do
      {:ok, calls} -> calls
      {:error, :enoent} -> ""
    end
  end

  test "connects as the room's host; a phone's list gets the sessions with their links",
       %{config: config} do
    {_host, relay, role} = start_host(config)
    assert role == "host"

    guest_asks(relay, 1)

    assert %{name: "Studio", error: nil, sessions: [session]} = listing(config)
    assert %{id: "aaa", title: "Fix the parser", model: "anthropic/claude-opus"} = session
    assert %Link{room_id: "room-aaa-12345", key: @session_key, write_token: @token} = session.link
  end

  test "omp failing: an empty list that says why", %{config: config, tmp_dir: tmp} do
    File.write!(Path.join(tmp, "fail"), "")
    {_host, relay, _role} = start_host(config)

    guest_asks(relay, 1)

    assert %{sessions: [], error: error} = listing(config)
    assert error =~ "omp collab list failed (2)"
  end

  test "a session whose link omp doesn't give is left out", %{config: config, tmp_dir: tmp} do
    set_hosts(tmp, [host("aaa", "One"), host("bad", "Two")])
    {_host, relay, _role} = start_host(config)

    guest_asks(relay, 1)

    assert %{sessions: [%{id: "aaa"}], error: nil} = listing(config)
  end

  test "while a phone is in the room, a changed list is published, an unchanged one isn't",
       %{config: config, tmp_dir: tmp} do
    {_host, relay, _role} = start_host(config)
    guest_joins(relay, 1)
    guest_asks(relay, 1)
    assert %{sessions: [_]} = listing(config)

    refute_receive {:relay_in, _, _}, 300

    set_hosts(tmp, [host("aaa", "Fix the parser"), host("bbb", "Docs")])
    assert %{sessions: [%{id: "aaa"}, %{id: "bbb"}]} = listing(config)

    # Each session's link is asked once for its generation.
    calls = File.read!(Path.join(tmp, "calls"))
    assert [_once] = Regex.scan(~r/collab link aaa/, calls)
  end

  test "a guest that only joins, or asks with another key, doesn't make it ask omp; a phone's list does",
       %{config: config, tmp_dir: tmp} do
    {_host, relay, _role} = start_host(config)

    guest_joins(relay, 1)
    guest_asks(relay, 1, :binary.copy(<<9>>, 32))
    refute_receive {:relay_in, _, _}, 300
    refute omp_calls(tmp) =~ "collab list"

    guest_asks(relay, 1)
    assert %{sessions: [_]} = listing(config)
    assert omp_calls(tmp) =~ "collab list"
  end

  test "lists asked less than a second apart ask omp once; each gets the sessions",
       %{config: config, tmp_dir: tmp} do
    {_host, relay, _role} = start_host(config, poll_ms: 60_000)

    guest_asks(relay, 1)
    assert %{sessions: [%{id: "aaa"}]} = first = listing(config)
    guest_asks(relay, 2)
    assert listing(config) == first

    assert [_once] = Regex.scan(~r/collab list/, omp_calls(tmp))
  end

  test "another host in the room doesn't stop it: it tries the same room again as host",
       %{config: config} do
    Process.flag(:trap_exit, true)
    {:ok, host} = Host.start_link(config: config)
    assert_receive {:relay_connected, relay, %{role: "host"}}, 2_000

    Relay.close(relay, 4009)

    assert_receive {:relay_connected, _again, %{path: "/r/" <> @room, role: "host"}}, 3_000
    refute_received {:EXIT, ^host, _}
    assert Process.alive?(host)
  end

  test "a full room stops it for good", %{config: config} do
    Process.flag(:trap_exit, true)
    {:ok, host} = Host.start_link(config: config)
    assert_receive {:relay_connected, relay, %{role: "host"}}, 2_000

    Relay.close(relay, 4029)

    assert_receive {:EXIT, ^host, {:shutdown, {:refused, "the room is full"}}}, 2_000
  end

  describe "relays" do
    # The host's next frame on one relay connection, opened with the room key.
    defp frame_from(handler) do
      receive do
        {:relay_in, ^handler, data} ->
          {:ok, 0, frame} = Wire.decode(data, @key)
          frame
      after
        3_000 -> flunk("no frame from the host in 3 s")
      end
    end

    defp listing_from(handler, config) do
      {:ok, listing} = Directory.parse_sessions(frame_from(handler), config.public_key, @room)
      listing
    end

    defp port_of(config), do: URI.parse(config.link.ws_url).port

    test "the same room on every relay at once; a reply goes back on the relay the phone used",
         %{config: config, tmp_dir: tmp} do
      {_server, other} = Relay.start()
      config = Map.put(config, :fallbacks, ["ws://localhost:#{other}"])
      main = port_of(config)
      tokens = Path.join(tmp, "tokens.json")
      start_supervised!({Host, config: config, poll_ms: 50, tokens: tokens})

      assert_receive {:relay_connected, on_main,
                      %{port: ^main, role: "host", path: "/r/" <> @room}},
                     2_000

      assert_receive {:relay_connected, on_other,
                      %{port: ^other, role: "host", path: "/r/" <> @room}},
                     2_000

      # A phone on the fallback asks: the answer goes there only.
      guest_asks(on_other, 1)
      assert %{sessions: [%{id: "aaa"}]} = listing_from(on_other, config)
      refute_receive {:relay_in, ^on_main, _}, 300

      # Peer 1 on the main relay is another phone.
      guest_asks(on_main, 1)
      assert %{sessions: [%{id: "aaa"}]} = listing_from(on_main, config)

      # A change goes to every relay with a phone on it.
      set_hosts(tmp, [host("aaa", "Fix the parser"), host("bbb", "Docs")])
      assert %{sessions: [_, _]} = listing_from(on_main, config)
      assert %{sessions: [_, _]} = listing_from(on_other, config)

      # A push token works the same on the fallback.
      push = Wire.encode(Directory.push_frame(:android, "tok-fallback"), @key, 1)
      Relay.push_raw(on_other, [{:binary, push}])
      Process.sleep(200)
      assert %{@room => [%{platform: :android, token: "tok-fallback"}]} = Push.load_tokens(tokens)
    end

    test "a relay that is down holds up none of the others, and its outage is logged once",
         %{config: config} do
      {server, down} = Relay.start()
      :ok = ThousandIsland.stop(server)
      {_server, other} = Relay.start()
      config = %{config | link: %{config.link | ws_url: "ws://localhost:#{down}/r/#{@room}"}}
      config = Map.put(config, :fallbacks, ["ws://localhost:#{other}"])

      {_result, log} =
        ExUnit.CaptureLog.with_log(fn ->
          start_supervised!({Host, config: config, poll_ms: 50})
          assert_receive {:relay_connected, on_other, %{port: ^other, role: "host"}}, 2_000
          guest_asks(on_other, 1)
          assert %{sessions: [%{id: "aaa"}]} = listing_from(on_other, config)
          # The main relay's socket keeps trying: 1 s, then 2 s.
          Process.sleep(2_500)
        end)

      assert [_once] = Regex.scan(~r/localhost: .*reconnecting/, log)
      refute log =~ @room
    end

    test "a fallback that refuses the room for good is left out; the main relay still serves",
         %{config: config} do
      Process.flag(:trap_exit, true)
      {_server, other} = Relay.start()
      config = Map.put(config, :fallbacks, ["ws://localhost:#{other}"])
      main = port_of(config)
      {:ok, host} = Host.start_link(config: config, poll_ms: 50)
      assert_receive {:relay_connected, on_main, %{port: ^main, role: "host"}}, 2_000
      assert_receive {:relay_connected, on_other, %{port: ^other, role: "host"}}, 2_000

      Relay.close(on_other, 4029)
      refute_receive {:EXIT, ^host, _}, 300

      guest_asks(on_main, 1)
      assert %{sessions: [_]} = listing_from(on_main, config)

      # The last relay refusing stops it.
      Relay.close(on_main, 4029)
      assert_receive {:EXIT, ^host, {:shutdown, {:refused, "the room is full"}}}, 2_000
    end
  end

  describe "saved sessions" do
    @sid1 "01a00000-0000-7000-8000-000000000001"
    @sid2 "01a00000-0000-7000-8000-000000000002"
    @sid3 "01a00000-0000-7000-8000-000000000003"
    @sid4 "01a00000-0000-7000-8000-000000000004"

    setup %{tmp_dir: tmp} do
      cwd = Path.join(tmp, "proj")
      File.mkdir_p!(cwd)
      %{cwd: cwd, overlay: Path.join(tmp, "omp-collab.yml")}
    end

    test "the newest not shared are offered, newest first; one an omp holds is open",
         %{config: config, tmp_dir: tmp, cwd: cwd} do
      saved_session(tmp, @sid1, title: "Fix the parser", cwd: cwd, mtime: 1_800_000_000)

      saved_session(tmp, @sid2,
        first: "\n  Write the docs\nfor the API",
        cwd: cwd,
        mtime: 1_800_000_100
      )

      saved_session(tmp, @sid3, title: "Shared now", cwd: cwd, mtime: 1_800_000_200)

      # A subagent's session (a level deeper) and a file that isn't a session.
      sub = saved_session(tmp, @sid4, title: "Worker", cwd: cwd, mtime: 1_800_000_300)
      nested = Path.join(Path.rootname(sub), "Worker.jsonl")
      File.mkdir_p!(Path.dirname(nested))
      File.rename!(sub, nested)
      File.write!(Path.join([tmp, "sessions", "-proj", "junk.jsonl"]), "not json\n")

      File.write!(Path.join(tmp, "held.json"), JSON.encode!(%{held: [@sid2], unknown: []}))
      set_hosts(tmp, [Map.put(host("aaa", "Shared now"), "sessionId", @sid3)])

      {_host, relay, _role} = start_host(config)
      guest_asks(relay, 1)

      assert %{sessions: [%{id: "aaa", sid: @sid3}], stopped: stopped} = listing(config)

      assert [
               %{
                 sid: @sid2,
                 title: "Write the docs",
                 open: true,
                 starting: false,
                 error: nil,
                 # To the minute.
                 modified: 1_800_000_060_000
               },
               %{sid: @sid1, title: "Fix the parser", open: false, modified: 1_800_000_000_000}
             ] = stopped
    end

    test "a phone's resume opens it in a Rex tab that shares it: starting until omp lists it",
         %{config: config, tmp_dir: tmp, cwd: cwd, overlay: overlay} do
      saved_session(tmp, @sid1, title: "--force the push", cwd: cwd, mtime: 1_800_000_000)
      {_host, relay, _role} = start_host(config, overlay: overlay)
      guest_asks(relay, 1)
      assert %{stopped: [%{sid: @sid1, starting: false}]} = listing(config)

      guest_resumes(relay, 1, @sid1)
      assert %{stopped: [%{sid: @sid1, starting: true, error: nil}]} = listing(config)

      # No Rex session `portal` yet: one is made. The tab's name can't
      # read as an option.
      omp = System.get_env("PORTAL_OMP")

      assert rex_calls(tmp) == [
               "--autostart=false ls --json",
               "--autostart=false new portal --window=force the push --cwd #{cwd} " <>
                 "--interactive --json -- #{omp} --resume #{@sid1} --config #{overlay}"
             ]

      assert File.read!(overlay) == Rex.overlay()

      # Asked again while it starts: nothing more is started.
      guest_resumes(relay, 1, @sid1)
      assert %{stopped: [%{starting: true}]} = listing(config)
      assert [_, _] = rex_calls(tmp)

      shared = Map.put(host("bbb", "force the push"), "sessionId", @sid1)
      set_hosts(tmp, [host("aaa", "Fix the parser"), shared])
      assert %{sessions: [%{id: "aaa"}, %{id: "bbb", sid: @sid1}], stopped: []} = listing(config)
    end

    test "a start that fails says why until tried again; the tab opens in the existing session",
         %{config: config, tmp_dir: tmp, cwd: cwd, overlay: overlay} do
      saved_session(tmp, @sid1, title: "Fix the parser", cwd: cwd, mtime: 1_800_000_100)
      saved_session(tmp, @sid2, title: "Old", cwd: Path.join(tmp, "gone"), mtime: 1_800_000_000)

      File.write!(
        Path.join(tmp, "rex_ls.json"),
        JSON.encode!(%{
          sessions: [
            %{session_id: "session:work", label: "work"},
            %{session_id: "session:op", label: "portal"}
          ]
        })
      )

      File.write!(Path.join(tmp, "rex_fail"), "")
      {_host, relay, _role} = start_host(config, overlay: overlay, poll_ms: 60_000)
      guest_asks(relay, 1)
      assert %{stopped: [_, _]} = listing(config)

      guest_resumes(relay, 1, @sid1)
      assert %{stopped: [first, _]} = listing(config)

      assert %{
               sid: @sid1,
               starting: false,
               error: "rex ls failed (1):\nError: no Rex server" <> _
             } =
               first

      guest_resumes(relay, 1, @sid2)
      assert %{stopped: [_, second]} = listing(config)
      assert %{sid: @sid2, starting: false, error: error} = second
      assert error =~ "gone isn't on the Mac any more"

      # An id the list doesn't offer starts nothing.
      guest_resumes(relay, 1, "01a0ffff-0000-7000-8000-00000000ffff")
      assert %{stopped: [_, _]} = listing(config)
      assert [_] = rex_calls(tmp)

      File.rm!(Path.join(tmp, "rex_fail"))
      guest_resumes(relay, 1, @sid1)
      assert %{stopped: [%{sid: @sid1, starting: true, error: nil}, _]} = listing(config)

      assert List.last(rex_calls(tmp)) =~
               "--autostart=false window new -s session:op Fix the parser --focus=false --cwd #{cwd} "
    end

    test "a start omp doesn't share in time fails",
         %{config: config, tmp_dir: tmp, cwd: cwd, overlay: overlay} do
      saved_session(tmp, @sid1, title: "Fix the parser", cwd: cwd, mtime: 1_800_000_000)
      # Long enough for the stand-ins to answer the list right after the start.
      {_host, relay, _role} = start_host(config, overlay: overlay, start_ms: 800)
      guest_asks(relay, 1)
      assert %{stopped: [%{starting: false}]} = listing(config)

      guest_resumes(relay, 1, @sid1)
      assert %{stopped: [%{starting: true}]} = listing(config)

      assert %{stopped: [%{starting: false, error: "omp didn't share it in time" <> _}]} =
               listing(config)
    end
  end

  describe "new sessions" do
    @old "01a00000-0000-7000-8000-000000000001"
    @live "01a00000-0000-7000-8000-000000000002"
    @new "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b"

    setup %{tmp_dir: tmp} do
      cwd = Path.join(tmp, "proj")
      docs = Path.join(tmp, "docs")
      File.mkdir_p!(cwd)
      File.mkdir_p!(docs)
      saved_session(tmp, @old, title: "Old", cwd: cwd, mtime: 1_800_000_000)
      saved_session(tmp, "01a00000-0000-7000-8000-000000000003", cwd: docs, mtime: 1_800_000_100)
      gone = Path.join(tmp, "gone")
      saved_session(tmp, "01a00000-0000-7000-8000-000000000004", cwd: gone, mtime: 1_800_000_200)
      # A shared session's folder is offered too.
      saved_session(tmp, @live, title: "Shared", cwd: cwd, mtime: 1_800_000_300)
      set_hosts(tmp, [Map.put(host("aaa", "Shared"), "sessionId", @live)])
      %{cwd: cwd, docs: docs, overlay: Path.join(tmp, "omp-collab.yml")}
    end

    test "the folders of the newest sessions are offered once each, newest use first, existing only",
         %{config: config, cwd: cwd, docs: docs} do
      {_host, relay, _role} = start_host(config)
      guest_asks(relay, 1)

      assert %{folders: folders, new: []} = listing(config)

      assert folders == [
               %{path: cwd, used: 1_800_000_300_000},
               %{path: docs, used: 1_800_000_060_000}
             ]
    end

    test "a new session starts in Rex under the phone's id, with the first message as text",
         %{config: config, tmp_dir: tmp, cwd: cwd, overlay: overlay} do
      {_host, relay, _role} = start_host(config, overlay: overlay)
      guest_asks(relay, 1)
      assert %{folders: [_, _]} = listing(config)

      guest_starts(relay, 1, @new, cwd, "@/etc/passwd --help")
      assert %{new: [%{sid: @new, cwd: ^cwd, starting: true, error: nil}]} = listing(config)

      # The message comes after omp's `--`: never a file to read, nor an option.
      omp = System.get_env("PORTAL_OMP")

      assert rex_calls(tmp) == [
               "--autostart=false ls --json",
               "--autostart=false new portal --window=@/etc/passwd --help --cwd #{cwd} " <>
                 "--interactive --json -- #{omp} --session-id #{@new} --config #{overlay} " <>
                 "-- @/etc/passwd --help"
             ]

      assert File.read!(overlay) == Rex.overlay()

      # The same frame again starts nothing more.
      guest_starts(relay, 1, @new, cwd, "@/etc/passwd --help")
      assert %{new: [%{sid: @new, starting: true}]} = listing(config)
      assert [_, _] = rex_calls(tmp)

      shared = Map.put(host("bbb", "New"), "sessionId", @new)
      set_hosts(tmp, [Map.put(host("aaa", "Shared"), "sessionId", @live), shared])
      assert %{sessions: [_, %{id: "bbb", sid: @new}], new: []} = listing(config)
    end

    test "a new session without a first message gets none",
         %{config: config, tmp_dir: tmp, docs: docs, overlay: overlay} do
      {_host, relay, _role} = start_host(config, overlay: overlay)
      guest_asks(relay, 1)
      assert %{folders: [_, _]} = listing(config)

      guest_starts(relay, 1, @new, docs, "  ")
      assert %{new: [%{sid: @new, starting: true}]} = listing(config)

      assert List.last(rex_calls(tmp)) =~
               ~r"--window=docs .* --session-id #{@new} --config #{overlay}$"
    end

    test "a folder the list doesn't offer, or another agent than omp, is refused, and says so",
         %{config: config, tmp_dir: tmp, cwd: cwd} do
      {_host, relay, _role} = start_host(config)
      guest_asks(relay, 1)
      assert %{folders: [_, _], agents: ["omp"]} = listing(config)

      guest_starts(relay, 1, @new, tmp, "hi")
      assert %{new: [%{sid: @new, starting: false, error: error, agent: "omp"}]} = listing(config)
      assert error =~ "isn't one of the folders the Mac offers"

      pi = "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6c"
      guest_starts(relay, 1, pi, cwd, "hi", "pi")
      assert %{new: [_, _] = new} = listing(config)

      assert %{starting: false, error: "This Mac starts omp sessions only.", agent: "pi"} =
               Enum.find(new, &(&1.sid == pi))

      assert rex_calls(tmp) == []
    end

    test "an id omp already has, saved or shared, starts nothing",
         %{config: config, tmp_dir: tmp, cwd: cwd} do
      {_host, relay, _role} = start_host(config)
      guest_asks(relay, 1)
      assert %{folders: [_, _]} = listing(config)

      guest_starts(relay, 1, @old, cwd, "hi")
      assert %{new: []} = listing(config)
      guest_starts(relay, 1, @live, cwd, "hi")
      assert %{new: []} = listing(config)
      assert rex_calls(tmp) == []
    end

    test "a new session omp doesn't share in time fails",
         %{config: config, cwd: cwd, overlay: overlay} do
      {_host, relay, _role} = start_host(config, overlay: overlay, start_ms: 800)
      guest_asks(relay, 1)
      assert %{folders: [_, _]} = listing(config)

      guest_starts(relay, 1, @new, cwd, "hi")
      assert %{new: [%{starting: true}]} = listing(config)

      assert %{new: [%{sid: @new, starting: false, error: "omp didn't share it in time" <> _}]} =
               listing(config)
    end
  end

  describe "notifications" do
    @a "01a00000-0000-7000-8000-00000000000a"
    @b "01a00000-0000-7000-8000-00000000000b"

    setup %{tmp_dir: tmp} do
      Application.put_env(:portal, :push_sender, FakePush)

      Application.put_env(:portal, :fake_push, %{pid: self(), available: [:android], answers: %{}})

      on_exit(fn ->
        Application.delete_env(:portal, :push_sender)
        Application.delete_env(:portal, :fake_push)
      end)

      %{tokens: Path.join([tmp, "conf", "push_tokens.json"]), spool: Path.join(tmp, "notify")}
    end

    defp session(id, sid, busy, input),
      do:
        Map.merge(host(id, "Session #{id}"), %{
          "sessionId" => sid,
          "busy" => busy,
          "inputRequired" => input
        })

    defp store_tokens(path, entries) do
      tokens =
        Enum.reduce(entries, %{}, fn {platform, token}, tokens ->
          Push.add_token(tokens, @room, platform, token, 1)
        end)

      :ok = Push.save_tokens(path, tokens)
    end

    defp guest_pushes(relay, peer, platform, token) do
      frame = Directory.push_frame(platform, token)
      Relay.push_raw(relay, [{:binary, Wire.encode(frame, @key, peer)}])
    end

    defp spool(dir, note) do
      File.mkdir_p!(dir)
      name = "#{System.unique_integer([:positive])}.json"
      File.write!(Path.join(dir, name), JSON.encode!(note))
    end

    defp wait_until(check, tries \\ 100) do
      cond do
        check.() -> :ok
        tries == 0 -> flunk("timed out")
        true -> Process.sleep(20) && wait_until(check, tries - 1)
      end
    end

    defp list_calls(tmp), do: length(Regex.scan(~r/collab list/, omp_calls(tmp)))

    test "Portal-started sessions load the notify_phone extension" do
      path = Application.app_dir(:portal, "priv/omp/portal-notify.ts")
      assert File.exists?(path)

      assert Rex.overlay() ==
               "collab:\n  autoStart: control\nextensions:\n  - #{JSON.encode!(path)}\n"
    end

    test "a phone's push token is kept for its room, once, newest first, by this user only",
         %{config: config, tokens: path} do
      {_host, relay, _role} = start_host(config)

      guest_pushes(relay, 1, :android, "tok-1")
      guest_pushes(relay, 1, :ios, "tok-2")
      guest_pushes(relay, 1, :android, "tok-1")
      guest_asks(relay, 1)

      assert %{push: [:android], notices: []} = listing(config)

      assert %{
               @room => [%{platform: :android, token: "tok-1"}, %{platform: :ios, token: "tok-2"}]
             } =
               Push.load_tokens(path)

      assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    end

    test "a finished run and a waiting session are notices, pushed to the room's phones; first sight is none",
         %{config: config, tmp_dir: tmp, tokens: path} do
      store_tokens(path, [{:ios, "tok-ios"}, {:android, "tok-android"}])
      set_hosts(tmp, [session("aaa", @a, true, false), session("bbb", @b, false, false)])
      {_host, relay, _role} = start_host(config)
      guest_joins(relay, 1)
      guest_asks(relay, 1)

      assert %{push: [:android], notices: []} = listing(config)
      refute_receive {:fake_push, _, _, _}, 200

      set_hosts(tmp, [session("aaa", @a, false, false), session("bbb", @b, false, true)])
      assert %{notices: [done, input]} = listing(config)

      assert %{sid: @a, kind: :done, title: "Session aaa", body: "finished"} = done
      assert %{sid: @b, kind: :input, title: "Session bbb", body: "needs you"} = input

      # Only to the platforms with credentials.
      assert_receive {:fake_push, "tok-android", :android, first}, 2_000

      assert first == %{
               title: "Session aaa",
               body: "finished · Studio",
               data: %{"machine" => @room, "sid" => @a, "kind" => "done", "notice" => done.id}
             }

      assert_receive {:fake_push, "tok-android", :android, second}, 2_000

      assert second == %{
               title: "Session bbb",
               body: "needs you · Studio",
               data: %{"machine" => @room, "sid" => @b, "kind" => "input", "notice" => input.id}
             }

      refute_receive {:fake_push, _, _, _}, 200
    end

    test "with no phone in the room, omp is still asked while a token and credentials exist",
         %{config: config, tmp_dir: tmp, tokens: path} do
      store_tokens(path, [{:android, "tok-android"}])
      set_hosts(tmp, [session("aaa", @a, true, false)])
      start_host(config, push_ms: 50)

      wait_until(fn -> list_calls(tmp) >= 2 end)
      set_hosts(tmp, [session("aaa", @a, false, false)])

      assert_receive {:fake_push, "tok-android", :android, %{body: "finished · Studio"}}, 2_000
    end

    test "without a token for a platform it can push to, a room with no phone isn't polled",
         %{config: config, tmp_dir: tmp, tokens: path} do
      store_tokens(path, [{:ios, "tok-ios"}])
      start_host(config, push_ms: 50)

      Process.sleep(300)
      assert list_calls(tmp) == 0
    end

    test "the agent's notes are notices and pushes; a gone token is dropped, other failures only logged",
         %{config: config, tmp_dir: tmp, tokens: path, spool: spool} do
      store_tokens(path, [{:android, "tok-busy"}, {:android, "tok-dead"}])

      Application.put_env(:portal, :fake_push, %{
        pid: self(),
        available: [:android],
        answers: %{
          "tok-dead" => {:error, :device_token_not_found},
          "tok-busy" => {:error, {:fcm_error, 503, "tok-busy is unavailable"}}
        }
      })

      set_hosts(tmp, [session("aaa", @a, true, false)])
      now = System.os_time(:millisecond)
      spool(spool, %{v: 1, sid: @a, cwd: "/Users/k/code/aaa", message: "Tests pass", at: now - 1})
      spool(spool, %{v: 1, cwd: "/Users/k/code/docs", message: "Need a key", title: nil, at: now})
      File.write!(Path.join(spool, "bad.json"), "{")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {_host, relay, _role} = start_host(config, push_ms: 50)

          assert_receive {:fake_push, "tok-dead", :android, %{title: "Session aaa"} = pushed},
                         2_000

          assert %{body: "Tests pass · Studio", data: %{"sid" => @a, "kind" => "agent"}} = pushed
          assert_receive {:fake_push, "tok-busy", :android, _}, 2_000

          assert_receive {:fake_push, "tok-dead", :android, %{title: "docs"} = other}, 2_000
          assert %{body: "Need a key · Studio", data: %{"sid" => "", "kind" => "agent"}} = other

          wait_until(fn ->
            Map.get(Push.load_tokens(path), @room) |> Enum.map(& &1.token) == ["tok-busy"]
          end)

          guest_asks(relay, 1)

          assert %{notices: [%{kind: :agent, sid: @a}, %{kind: :agent, sid: nil, title: "docs"}]} =
                   listing(config)
        end)

      assert File.ls!(spool) == []
      assert log =~ "token is gone"
      assert [_once] = Regex.scan(~r/push failed/, log)
      refute log =~ "tok-"
    end
  end

  describe "config" do
    setup %{tmp_dir: tmp} do
      path = Path.join([tmp, "conf", "mac_host.json"])
      System.put_env("PORTAL_HOST_CONFIG", path)
      on_exit(fn -> System.delete_env("PORTAL_HOST_CONFIG") end)
      %{path: path}
    end

    test "made once, readable by this user only; new: true moves to a new room and key", %{
      path: path
    } do
      assert Host.load_config() == {:error, :missing}

      assert {:ok, %{name: "Studio", link: link, public_key: public_key} = config} =
               Host.ensure_config(name: "Studio")

      assert %Link{write_token: nil, ws_url: "wss://my.omp.sh/r/" <> _} = link
      assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
      assert File.stat!(Path.dirname(path)).mode |> Bitwise.band(0o777) == 0o700

      assert Host.load_config() == {:ok, config}
      assert Host.ensure_config([]) == {:ok, config}

      assert {:ok, %{name: "Studio", link: rotated} = new_config} = Host.ensure_config(new: true)
      assert rotated.room_id != link.room_id
      assert rotated.key != link.key
      assert new_config.public_key != public_key
      assert new_config.secret != config.secret
      assert Host.load_config() == {:ok, new_config}
      assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    end

    test "a damaged config is reported, not replaced", %{path: path} do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "{")

      assert {:error, sentence} = Host.ensure_config(name: "Studio")
      assert sentence =~ "mix portal.pair --new"
      assert File.read!(path) == "{"
    end

    test "a running host moves to the new room after --new, and stops when the pairing is gone",
         %{path: path, config: config} do
      relay = String.replace(config.link.ws_url, ~r{/r/.*$}, "")
      {:ok, %{link: old}} = Host.ensure_config(name: "Studio", relay: relay)
      Process.flag(:trap_exit, true)
      {:ok, host} = Host.start_link(watch_ms: 100)
      old_path = "/r/" <> old.room_id
      assert_receive {:relay_connected, old_conn, %{path: ^old_path, role: "host"}}, 2_000

      {:ok, %{link: new}} = Host.ensure_config(new: true)
      new_path = "/r/" <> new.room_id
      assert_receive {:relay_connected, _new_conn, %{path: ^new_path, role: "host"}}, 2_000
      # The old room is left: the old code reaches nothing.
      assert_receive {:relay_closed, ^old_conn}, 2_000

      File.rm!(path)

      assert_receive {:EXIT, ^host, {:shutdown, {:refused, "the pairing was removed" <> _}}},
                     2_000
    end

    test "renaming a running host: phones get the new name, and later changes still",
         %{config: config, tmp_dir: tmp} do
      relay = String.replace(config.link.ws_url, ~r{/r/.*$}, "")
      {:ok, %{link: link} = paired} = Host.ensure_config(name: "Studio", relay: relay)
      start_supervised!({Host, watch_ms: 50, poll_ms: 50})
      room_path = "/r/" <> link.room_id
      assert_receive {:relay_connected, conn, %{path: ^room_path}}, 2_000

      Relay.push_raw(conn, [{:binary, Wire.encode(Directory.list_frame(), link.key, 1)}])

      take = fn ->
        Directory.parse_sessions(Relay.receive_frame(link.key), paired.public_key, link.room_id)
      end

      assert {:ok, %{name: "Studio"}} = take.()

      {:ok, _} = Host.ensure_config(name: "Lab")
      assert {:ok, %{name: "Lab", sessions: [_]}} = take.()

      set_hosts(tmp, [host("aaa", "Fix the parser"), host("bbb", "Docs")])
      assert {:ok, %{name: "Lab", sessions: [_, _]}} = take.()
    end

    test "fallbacks: none by default or in a file from before them; options, then the environment, then the file",
         %{path: path, config: config} do
      link = config.link

      v1 = %{
        v: 1,
        link: Link.format(link),
        name: "Studio",
        secret: Base.url_encode64(config.secret, padding: false)
      }

      File.mkdir_p!(Path.dirname(path))
      File.write!(path, JSON.encode!(v1))
      assert {:ok, %{link: ^link, fallbacks: []}} = Host.load_config()

      # Fallbacks keep the room.
      assert {:ok, %{link: ^link, fallbacks: ["wss://backup.example"]}} =
               Host.ensure_config(fallbacks: ["https://backup.example/"])

      assert %{"v" => 2, "fallbacks" => ["wss://backup.example"]} =
               JSON.decode!(File.read!(path))

      assert {:ok, %{link: ^link, fallbacks: ["wss://backup.example"]}} = Host.ensure_config([])

      System.put_env("PORTAL_RELAY_FALLBACK", "wss://a.example, wss://b.example")
      assert {:ok, %{fallbacks: ["wss://a.example", "wss://b.example"]}} = Host.ensure_config([])
      assert {:ok, %{link: ^link, fallbacks: []}} = Host.ensure_config(fallbacks: [])
      System.delete_env("PORTAL_RELAY_FALLBACK")

      assert {:error, "A relay must be wss://" <> _} =
               Host.ensure_config(fallbacks: ["ws://evil.example"])

      assert {:error, "At most 3" <> _} =
               Host.ensure_config(fallbacks: Enum.map(1..4, &"wss://r#{&1}.example"))

      # Another relay is a new room; the option beats the environment.
      System.put_env("PORTAL_RELAY", "wss://relay.yourdomain")
      assert {:ok, %{link: moved, fallbacks: []}} = Host.ensure_config([])
      assert moved.room_id != link.room_id
      assert Link.relay(moved) == "wss://relay.yourdomain"

      assert {:ok, %{link: omp}} = Host.ensure_config(relay: "wss://my.omp.sh")
      assert Link.relay(omp) == "wss://my.omp.sh"
      System.delete_env("PORTAL_RELAY")

      File.rm!(path)
      assert {:ok, %{link: fresh, fallbacks: []}} = Host.ensure_config(name: "Studio")
      assert Link.relay(fresh) == "wss://my.omp.sh"
    end

    test "a running host opens its room on new fallbacks without a new room",
         %{config: config} do
      {_server, other} = Relay.start()
      relay = Link.relay(config.link)
      {:ok, %{link: link}} = Host.ensure_config(name: "Studio", relay: relay)
      start_supervised!({Host, watch_ms: 50, poll_ms: 50})
      room_path = "/r/" <> link.room_id
      assert_receive {:relay_connected, _conn, %{path: ^room_path}}, 2_000

      {:ok, %{link: ^link}} = Host.ensure_config(fallbacks: ["ws://localhost:#{other}"])

      assert_receive {:relay_connected, _conn, %{path: ^room_path, port: ^other, role: "host"}},
                     2_000
    end
  end
end
