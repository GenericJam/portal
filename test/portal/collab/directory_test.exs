defmodule Portal.Collab.DirectoryTest do
  use ExUnit.Case, async: true

  alias Portal.Collab.Directory
  alias Portal.Collab.Link

  setup do
    link = Directory.new_room("wss://relay.example")
    {public, secret} = Directory.new_keys()
    mac = %{name: "Studio", room: link.room_id, secret: secret}
    %{link: link, public: public, secret: secret, mac: mac}
  end

  # A frame as the phone gets it off the wire: decoded, string keys.
  defp wire(frame), do: frame |> JSON.encode!() |> JSON.decode!()

  test "a list is taken only when the paired Mac's key signed it for this room, unchanged", %{
    link: link,
    public: public,
    mac: mac
  } do
    room = link.room_id
    signed = Directory.sessions_frame(mac, [], nil, 1_000)

    assert {:ok, %{name: "Studio", sessions: [], at: 1_000}} =
             Directory.parse_sessions(wire(signed), public, room)

    {_other_public, other_secret} = Directory.new_keys()
    other = Directory.sessions_frame(%{mac | secret: other_secret}, [], nil, 1_000)
    assert Directory.parse_sessions(wire(other), public, room) == :error

    changed = %{signed | body: String.replace(signed.body, "Studio", "Evil Mac")}
    assert Directory.parse_sessions(wire(changed), public, room) == :error

    # Signed by the Mac, but for another of its rooms (an older pairing).
    elsewhere = Directory.sessions_frame(%{mac | room: "old-room-0123"}, [], nil, 1_000)
    assert Directory.parse_sessions(wire(elsewhere), public, room) == :error
  end

  test "a pairing name is shown without control or direction characters", %{
    link: link,
    public: public,
    mac: mac
  } do
    name = "\u202Eoiduts\u0007 \u200BMac\n"

    assert {:ok, %{name: "oiduts Mac"}} =
             link |> Directory.pair_link(name, public) |> Directory.from_text()

    frame = Directory.sessions_frame(%{mac | name: name}, [], nil, 1_000)

    assert {:ok, %{name: "oiduts Mac"}} =
             Directory.parse_sessions(wire(frame), public, link.room_id)
  end

  test "a resume frame is taken only with an agent session id that can't read as an option" do
    sid = "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb"
    assert Directory.resume_sid(wire(Directory.resume_frame(sid))) == {:ok, sid}

    for ok <- ["ses_3f9a1c2b7e0dZq4Kx8mNpR", "01A18DE2-53C8"] do
      assert Directory.resume_sid(wire(Directory.resume_frame(ok))) == {:ok, ok}
    end

    for bad <- [
          "-01a18de2-53c8",
          "--config=/tmp/x",
          "_ses_3f9a1c2b",
          "ses_3f9a.1c2b",
          "ses_1c2/../x",
          "01a1 8de2",
          "",
          42
        ] do
      assert Directory.resume_sid(%{"t" => "resume", "v" => 1, "sid" => bad}) == :error
    end

    assert Directory.resume_sid(%{"t" => "resume", "v" => 2, "sid" => sid}) == :error
    assert Directory.resume_sid(Directory.list_frame() |> wire()) == :error
  end

  test "stopped sessions come through the signed list; one without a valid id is left out", %{
    link: link,
    public: public,
    mac: mac
  } do
    stopped = [
      %{
        sid: "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb",
        title: "Fix the parser",
        cwd: "/Users/k/app",
        modified: 1_800_000_000_000,
        open: false,
        starting: true,
        error: nil,
        path: "/never/sent.jsonl"
      },
      %{sid: "--config=/tmp/x", title: "Bad", open: false, starting: false, error: nil}
    ]

    frame = Directory.sessions_frame(mac, [], nil, 1_000, stopped: stopped)
    refute frame.body =~ "/never/sent.jsonl"

    assert {:ok, %{stopped: [only]}} = Directory.parse_sessions(wire(frame), public, link.room_id)

    assert only == %{
             sid: "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb",
             title: "Fix the parser",
             cwd: "/Users/k/app",
             modified: 1_800_000_000_000,
             open: false,
             starting: true,
             error: nil,
             agent: "omp"
           }
  end

  test "folders and new sessions come through the signed list; bad ones are left out", %{
    link: link,
    public: public,
    mac: mac
  } do
    sid = "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b"

    folders = [
      %{path: "/Users/k/app", used: 1_800_000_000_000, extra: "never sent"},
      %{path: "relative/path", used: 1},
      %{path: "/Users/k/bad\nline", used: 1},
      %{path: "/Users/k/docs", used: nil}
    ]

    new = [
      %{sid: sid, cwd: "/Users/k/app", starting: true, error: nil},
      %{sid: "-bad", cwd: "/Users/k/app", starting: false, error: nil},
      %{sid: "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb", cwd: nil, starting: false, error: "no rex"}
    ]

    frame = Directory.sessions_frame(mac, [], nil, 1_000, folders: folders, new: new)
    refute frame.body =~ "never sent"

    assert {:ok, listing} = Directory.parse_sessions(wire(frame), public, link.room_id)

    assert listing.folders == [
             %{path: "/Users/k/app", used: 1_800_000_000_000},
             %{path: "/Users/k/docs", used: nil}
           ]

    assert listing.new == [
             %{sid: sid, cwd: "/Users/k/app", starting: true, error: nil, agent: "omp"},
             %{
               sid: "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb",
               cwd: nil,
               starting: false,
               error: "no rex",
               agent: "omp"
             }
           ]

    # A list from before folders and new sessions has none.
    assert {:ok, %{folders: [], new: []}} =
             Directory.parse_sessions(
               wire(Directory.sessions_frame(mac, [], nil, 2_000)),
               public,
               link.room_id
             )
  end

  test "agents come through the signed list; absent or bad ones mean omp", %{
    link: link,
    public: public,
    mac: mac
  } do
    sid = "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b"
    session_link = Directory.new_room("wss://relay.example")
    pi = %{"instanceId" => "p1", "sessionId" => sid, "agent" => "pi"}
    omp = %{"instanceId" => "o1", "sessionId" => sid}
    odd = %{"instanceId" => "x1", "sessionId" => sid, "agent" => "Pi; rm"}

    frame =
      Directory.sessions_frame(
        mac,
        [{pi, session_link}, {omp, session_link}, {odd, session_link}],
        nil,
        1_000,
        stopped: [%{sid: sid, open: false, starting: false, agent: "pi"}],
        new: [%{sid: sid, starting: true, agent: "pi"}, %{sid: sid, starting: true}],
        agents: ["omp", "pi", "PI", 42, "pi"]
      )

    assert {:ok, listing} = Directory.parse_sessions(wire(frame), public, link.room_id)

    assert Enum.map(listing.sessions, &{&1.id, &1.agent}) == [
             {"p1", "pi"},
             {"o1", "omp"},
             {"x1", "omp"}
           ]

    assert [%{agent: "pi"}] = listing.stopped
    assert [%{agent: "pi"}, %{agent: "omp"}] = listing.new
    assert listing.agents == ["omp", "pi"]

    # A host from before agents: its sessions are omp's, and it starts omp only.
    old = Directory.sessions_frame(mac, [{omp, session_link}], nil, 2_000)
    refute old.body =~ "agent"

    assert {:ok, %{sessions: [%{agent: "omp"}], agents: ["omp"]}} =
             Directory.parse_sessions(wire(old), public, link.room_id)

    nothing = Directory.sessions_frame(mac, [], nil, 3_000, agents: ["Bad!"])

    assert {:ok, %{agents: ["omp"]}} =
             Directory.parse_sessions(wire(nothing), public, link.room_id)
  end

  test "a new frame is taken only with a session id, an absolute folder, a bounded text and an agent" do
    sid = "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b"
    frame = Directory.new_frame(sid, "/Users/k/app", "@notes.md fix it", "pi")

    assert Directory.new_request(wire(frame)) ==
             {:ok, %{sid: sid, cwd: "/Users/k/app", text: "@notes.md fix it", agent: "pi"}}

    good = wire(frame)

    # A phone from before agents sends none: omp.
    assert {:ok, %{agent: "omp"}} = Directory.new_request(Map.delete(good, "agent"))

    for {key, bad} <- [
          {"sid", "--config=/tmp/x"},
          {"cwd", "relative"},
          {"cwd", "/Users/k/\u0000app"},
          {"cwd", 42},
          {"text", "a\u0000b"},
          {"text", String.duplicate("a", 16_385)},
          {"text", nil},
          {"agent", "PI"},
          {"agent", "-pi"},
          {"agent", ""},
          {"agent", nil},
          {"agent", String.duplicate("a", 17)}
        ] do
      assert Directory.new_request(Map.put(good, key, bad)) == :error
    end

    assert Directory.new_request(Map.put(good, "v", 2)) == :error
    assert Directory.new_request(wire(Directory.resume_frame(sid))) == :error
  end

  test "a push frame is taken only with a known platform and a printable token" do
    token = String.duplicate("a", 4_096)
    frame = Directory.push_frame(:ios, token)
    assert Directory.push_request(wire(frame)) == {:ok, %{platform: :ios, token: token}}

    assert Directory.push_request(wire(Directory.push_frame(:android, "fcm:AB-c_d"))) ==
             {:ok, %{platform: :android, token: "fcm:AB-c_d"}}

    good = wire(frame)

    for {key, bad} <- [
          {"platform", "windows"},
          {"platform", nil},
          {"token", ""},
          {"token", "has space"},
          {"token", "line\nbreak"},
          {"token", "é"},
          {"token", token <> "a"},
          {"token", 42}
        ] do
      assert Directory.push_request(Map.put(good, key, bad)) == :error
    end

    assert Directory.push_request(Map.put(good, "v", 2)) == :error
    assert Directory.push_request(wire(Directory.list_frame())) == :error
  end

  test "push platforms and notices come through the signed list, bounded and checked", %{
    link: link,
    public: public,
    mac: mac
  } do
    sid = "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b"

    notices =
      for n <- 1..22 do
        %{
          id: "1800000000000-#{n}",
          sid: sid,
          kind: :done,
          title: "Run #{n}",
          body: "finished",
          at: n
        }
      end

    odd = [
      %{
        id: "a",
        sid: "--config",
        kind: :agent,
        title: "",
        body: "Tests\npass\u0007\u202E",
        at: 30
      },
      %{id: "b", sid: sid, kind: "reboot", title: "Bad", body: "x", at: 31},
      %{id: "", sid: sid, kind: :input, title: "Bad", body: "x", at: 32},
      %{
        id: "c",
        sid: sid,
        kind: :input,
        title: "Late",
        body: String.duplicate("b", 2_001),
        at: 33
      }
    ]

    frame =
      Directory.sessions_frame(mac, [], nil, 1_000,
        push: [:android, "ios", "windows", :android],
        notices: notices ++ odd
      )

    assert {:ok, listing} = Directory.parse_sessions(wire(frame), public, link.room_id)
    assert listing.push == [:android, :ios]

    # The 20 newest are read: the 16 newest runs and the 4 odd ones, of
    # which the 2 valid stay.
    assert Enum.map(listing.notices, & &1.id) ==
             Enum.map(7..22, &"1800000000000-#{&1}") ++ ["a", "c"]

    assert hd(listing.notices) == %{
             id: "1800000000000-7",
             sid: sid,
             kind: :done,
             title: "Run 7",
             body: "finished",
             at: 7
           }

    assert [
             %{id: "a", sid: nil, kind: :agent, title: "omp", body: "Tests\npass"},
             %{id: "c", kind: :input, title: "Late", body: body, at: 33}
           ] = Enum.take(listing.notices, -2)

    assert String.length(body) == 2_000
    assert String.ends_with?(body, "…")

    # A list from before notifications has none.
    assert {:ok, %{push: [], notices: []}} =
             Directory.parse_sessions(
               wire(Directory.sessions_frame(mac, [], nil, 2_000)),
               public,
               link.room_id
             )
  end

  test "check words: four words of the list, the same for the same pairing only", %{
    link: link,
    public: public
  } do
    words = Directory.check_words(link, public)
    assert [_, _, _, _] = words
    assert Enum.all?(words, &Regex.match?(~r/\A[a-z]{3,8}\z/, &1))
    assert Directory.check_words(link, public) == words

    {other_public, _secret} = Directory.new_keys()
    refute Directory.check_words(link, other_public) == words
    refute Directory.check_words(%{link | key: :binary.copy(<<1>>, 32)}, public) == words

    # Fixed input, fixed words: the Mac and the phone agree across versions.
    fixed = %Portal.Collab.Link{
      ws_url: "wss://relay.example/r/room",
      room_id: "room",
      key: :binary.copy(<<0>>, 32)
    }

    assert Directory.check_words(fixed, :binary.copy(<<0>>, 32)) == [
             "about",
             "concert",
             "virtual",
             "rubber"
           ]
  end

  describe "fallback relays in the pairing code" do
    test "a code without f has none; with f the same room and key on each", %{
      link: link,
      public: public
    } do
      assert {:ok, %{link: ^link, public_key: ^public, fallbacks: []}} =
               link |> Directory.pair_link("Studio", public) |> Directory.from_text()

      code =
        Directory.pair_link(link, "Studio", public, ["wss://my.omp.sh", "ws://localhost:4000"])

      assert [_, _] = Regex.scan(~r/[?&]f=/, code)

      assert {:ok, %{link: ^link, name: "Studio", fallbacks: fallbacks}} =
               Directory.from_text(code)

      assert fallbacks == ["wss://my.omp.sh", "ws://localhost:4000"]
    end

    test "a code from before fallbacks still pairs", %{link: link, public: public} do
      old =
        "portal://mac?" <>
          URI.encode_query(%{
            "l" => Link.format(link),
            "n" => "Studio",
            "p" => Base.url_encode64(public, padding: false)
          })

      assert {:ok, %{link: ^link, fallbacks: []}} = Directory.from_text(old)
    end

    test "a bad fallback, a plain ws:// one off localhost or more than 3 is damaged", %{
      link: link,
      public: public
    } do
      code = Directory.pair_link(link, "Studio", public)
      damaged = {:error, "That pairing code is damaged: show it again."}

      assert Directory.from_text(code <> "&f=ws%3A%2F%2Fevil.example") == damaged
      assert Directory.from_text(code <> "&f=not-a-relay") == damaged

      four = Enum.map_join(1..4, fn n -> "&f=wss%3A%2F%2Fr#{n}.example" end)
      assert Directory.from_text(code <> four) == damaged

      # The main relay again, or the same one twice, counts once and not at all.
      again = "&f=wss%3A%2F%2Frelay.example&f=wss%3A%2F%2Fr1.example&f=wss%3A%2F%2Fr1.example"
      assert {:ok, %{fallbacks: ["wss://r1.example"]}} = Directory.from_text(code <> again)
    end
  end
end
