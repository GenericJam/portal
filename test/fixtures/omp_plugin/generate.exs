# Writes test/fixtures/omp_plugin/vectors.json: the bytes the Mac side of
# Portal makes and reads (pairing codes, check words, sealed frames, signed
# listings, the phone's requests, config and token files, push relay
# requests, notices), from fixed inputs. The omp plugin (GenericJam/omp-portal,
# the Mac side in TypeScript) checks itself against this file, and
# Portal.OmpPluginVectorsTest checks that this code still makes it.
#
#     MIX_ENV=test mix run test/fixtures/omp_plugin/generate.exs
#
# Everything is fixed but the IVs of Wire.encode/3 (random by design): those
# vectors give the bytes and what they open to.

defmodule Portal.OmpPluginVectors do
  @moduledoc false

  alias Mix.Portal.Host
  alias Mix.Portal.Notices
  alias Mix.Portal.Push
  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Wire

  def path, do: Path.expand("vectors.json", __DIR__)

  def b64(bin), do: Base.url_encode64(bin, padding: false)

  def seed, do: :crypto.hash(:sha256, "omp-portal vectors: signing seed")
  def room_key, do: :crypto.hash(:sha256, "omp-portal vectors: room key")
  def room, do: "Vectors_Room-0123456789"

  def public_key do
    {public, _} = :crypto.generate_key(:eddsa, :ed25519, seed())
    public
  end

  def link(relay \\ Link.default_relay()),
    do: %Link{ws_url: "#{relay}/r/#{room()}", room_id: room(), key: room_key()}

  @doc "The deterministic vectors: what this code makes from the fixed inputs."
  def deterministic do
    %{
      "keys" => %{"seed" => b64(seed()), "public" => b64(public_key())},
      "links" => links(),
      "relay_urls" => relay_urls(),
      "pairings" => pairings(),
      "check_words" => check_words(),
      "seal" => seal(),
      "listings" => listings(),
      "requests" => requests(),
      "config" => config(),
      "tokens" => tokens(),
      "truncate" => truncate(),
      "notices" => notices()
    }
  end

  defp link_json(%Link{} = l) do
    %{
      "ws_url" => l.ws_url,
      "room_id" => l.room_id,
      "key" => b64(l.key),
      "write_token" => if(l.write_token, do: b64(l.write_token)),
      "format" => Link.format(l)
    }
  end

  defp links do
    key = b64(room_key())
    full = b64(room_key() <> :binary.copy(<<7>>, 16))
    r = room()

    inputs = [
      "#{r}.#{key}",
      "#{r}##{key}",
      "#{r}.#{full}",
      "relay.example.com/r/#{r}.#{key}",
      "relay.example.com:8443/r/#{r}.#{key}",
      "https://relay.example.com/r/#{r}.#{key}",
      "wss://relay.example.com:443/r/#{r}.#{full}",
      "ws://localhost:47811/r/#{r}.#{key}",
      "https://my.omp.sh/#relay.example.com/r/#{r}.#{key}",
      "https://relay.example.com/r/#{r}%23#{key}",
      "ws://relay.example.com/r/#{r}.#{key}",
      "wss://relay.example.com/r/#{r}",
      "wss://relay.example.com/r/#{r}.AAAA",
      "nonsense"
    ]

    for text <- inputs do
      case Link.parse(text) do
        {:ok, link} -> %{"input" => text, "ok" => link_json(link)}
        {:error, sentence} -> %{"input" => text, "error" => sentence}
      end
    end
  end

  defp relay_urls do
    inputs = [
      "wss://relay.example.com",
      "https://relay.example.com/",
      " wss://relay.example.com:8443 ",
      "wss://relay.example.com:443",
      "ws://localhost:4000",
      "ws://relay.example.com",
      "wss://relay.example.com/r/room",
      "wss://user@relay.example.com",
      "relay.example.com"
    ]

    for text <- inputs do
      case Link.relay_url(text) do
        {:ok, origin} -> %{"input" => text, "ok" => origin}
        {:error, sentence} -> %{"input" => text, "error" => sentence}
      end
    end
  end

  defp pairings do
    cases = [
      {link(), "Studio", []},
      {link(), "Kevin's MacBook Pro (2)", ["wss://fallback.example.com", "ws://localhost:4000"]},
      {link("wss://relay.example.com:8443"), "Ünïcode ✓ & = + / ?",
       ["wss://a.example", "wss://b.example:444", "wss://c.example"]},
      {link("ws://localhost:47811"), "Local", []}
    ]

    for {link, name, fallbacks} <- cases do
      {:ok, fallbacks} = Directory.fallbacks(fallbacks, Link.relay(link))
      code = Directory.pair_link(link, name, public_key(), fallbacks)
      {:ok, decoded} = Directory.from_text(code)

      %{
        "link" => Link.format(link),
        "name" => name,
        "public" => b64(public_key()),
        "fallbacks" => fallbacks,
        "code" => code,
        "check_words" => Directory.check_words(link, public_key()),
        "decoded" => %{
          "link" => link_json(decoded.link),
          "name" => decoded.name,
          "public" => b64(decoded.public_key),
          "fallbacks" => decoded.fallbacks
        }
      }
    end
  end

  defp check_words do
    for i <- 0..5 do
      key = :crypto.hash(:sha256, "check #{i}")
      {public, _} = :crypto.generate_key(:eddsa, :ed25519, :crypto.hash(:sha256, "seed #{i}"))

      l = %Link{
        ws_url: "wss://my.omp.sh/r/room-#{i}-abcdef",
        room_id: "room-#{i}-abcdef",
        key: key
      }

      %{
        "room" => l.room_id,
        "key" => b64(key),
        "public" => b64(public),
        "words" => Directory.check_words(l, public)
      }
    end
  end

  # AES-256-GCM with a fixed IV, as Wire.seal/2 does with a random one.
  defp seal do
    key = room_key()
    iv = :binary.copy(<<1, 2, 3>>, 4)
    plaintext = JSON.encode!(Directory.list_frame())
    {ct, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plaintext, <<>>, 16, true)
    sealed = iv <> ct <> tag
    {:ok, ^plaintext} = Wire.open(key, sealed)
    %{"key" => b64(key), "iv" => b64(iv), "plaintext" => plaintext, "sealed" => b64(sealed)}
  end

  def hosts do
    [
      %{
        "instanceId" => "a1b2c3d4e5f60718",
        "generation" => 2,
        "pid" => 4242,
        "sessionId" => "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb",
        "sessionName" => "Fix the relay",
        "cwd" => "/Users/me/code/relay",
        "model" => %{"provider" => "anthropic", "id" => "claude-opus-5"},
        "startedAt" => 1_796_000_000_000,
        "participants" => 2,
        "relayConnected" => true,
        "inputRequired" => true,
        "busy" => false,
        "access" => "control"
      },
      %{
        "instanceId" => "0f0e0d0c0b0a0908",
        "generation" => 1,
        "sessionId" => "0b6f5d1e-1111-4222-8333-444455556666",
        "sessionName" => nil,
        "cwd" => "/tmp/x",
        "model" => nil,
        "startedAt" => nil,
        "participants" => 0,
        "inputRequired" => nil,
        "busy" => true,
        "agent" => "pi"
      }
    ]
  end

  defp listings do
    mac = %{name: "Studio", room: room(), secret: seed()}
    [h1, h2] = hosts()

    {:ok, l1} =
      Link.parse("#{room()}-s1.#{b64(:crypto.hash(:sha256, "s1") <> :binary.copy(<<9>>, 16))}")

    {:ok, l2} =
      Link.parse(
        "relay.example.com/r/#{room()}-s2.#{b64(:crypto.hash(:sha256, "s2") <> :binary.copy(<<8>>, 16))}"
      )

    extra = [
      stopped: [
        %{
          sid: "11111111-2222-4333-8444-555566667777",
          title: "Old work",
          cwd: "/Users/me/code/old",
          modified: 1_795_999_940_000,
          open: false,
          starting: true,
          error: nil,
          agent: "omp"
        },
        %{
          sid: "22222222-2222-4333-8444-555566667777",
          title: nil,
          cwd: "/Users/me/code/held",
          modified: 1_795_999_880_000,
          open: true,
          starting: false,
          error: "Its folder /Users/me/code/held isn't on the Mac any more.",
          agent: "pi"
        }
      ],
      folders: [
        %{path: "/Users/me/code/relay", used: 1_796_000_000_000},
        %{path: "/Users/me/code/old", used: 1_795_999_940_000}
      ],
      new: [
        %{
          sid: "33333333-2222-4333-8444-555566667777",
          cwd: "/Users/me/code/relay",
          starting: true,
          error: nil,
          agent: "pi"
        }
      ],
      push: ["android", "ios"],
      agents: ["omp", "pi"],
      notices: [
        %{
          id: "1796000000000-1",
          sid: "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb",
          kind: :input,
          title: "Fix the relay",
          body: "needs you",
          at: 1_796_000_000_000
        },
        %{
          id: "1796000000001-2",
          sid: nil,
          kind: :agent,
          title: "relay",
          body: "Tests pass.\nReady to ship.",
          at: 1_796_000_000_001
        }
      ]
    ]

    cases = [
      {"full",
       Directory.sessions_frame(mac, [{h1, l1}, {h2, l2}], nil, 1_796_000_000_123, extra)},
      {"empty", Directory.sessions_frame(mac, [], nil, 1_796_000_000_124)},
      {"error", Directory.sessions_frame(mac, [], "omp isn't on the PATH.", 1_796_000_000_125)}
    ]

    for {name, frame} <- cases do
      wire = frame |> JSON.encode!() |> JSON.decode!()
      {:ok, listing} = Directory.parse_sessions(wire, public_key(), room())
      %{"name" => name, "frame" => wire, "parsed" => listing_json(listing)}
    end
    |> then(
      &%{
        "mac" => %{"name" => "Studio", "room" => room()},
        "hosts" => hosts(),
        "links" => [Link.format(l1), Link.format(l2)],
        "extra" => extra_json(extra),
        "cases" => &1
      }
    )
  end

  defp extra_json(extra), do: extra |> Map.new() |> JSON.encode!() |> JSON.decode!()

  def listing_json(listing) do
    sessions = Enum.map(listing.sessions, &Map.update!(&1, :link, fn l -> link_json(l) end))
    listing |> Map.put(:sessions, sessions) |> JSON.encode!() |> JSON.decode!()
  end

  defp requests do
    sid = "01a18de2-53c8-72f6-ab5a-bc6ec2b558cb"

    frames = %{
      "list" => Directory.list_frame(),
      "resume" => Directory.resume_frame(sid),
      "new" => Directory.new_frame(sid, "/Users/me/code/relay", "Fix the tests", "omp"),
      "new_pi" => Directory.new_frame(sid, "/Users/me/code/relay", "", "pi"),
      "push_android" => Directory.push_frame(:android, "fcm-token:APA91b-fake"),
      "push_ios" => Directory.push_frame(:ios, "0f" |> String.duplicate(32))
    }

    candidates = [
      %{"t" => "list", "v" => 1},
      %{"t" => "list", "v" => 2},
      %{"t" => "resume", "v" => 1, "sid" => sid},
      %{"t" => "resume", "v" => 1, "sid" => "-01a18de2-53c8"},
      %{"t" => "resume", "v" => 1, "sid" => "01A18DE2-53C8"},
      %{"t" => "resume", "v" => 1, "sid" => "01a1"},
      %{"t" => "resume", "v" => 1, "sid" => 42},
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/Users/me/x", "text" => ""},
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/a", "text" => "", "agent" => "pi"},
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/a", "text" => "", "agent" => "omp"},
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/a", "text" => "", "agent" => "PI"},
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/a", "text" => "", "agent" => "-pi"},
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/a", "text" => "", "agent" => nil},
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/a", "text" => "", "agent" => 7},
      %{
        "t" => "new",
        "v" => 1,
        "sid" => sid,
        "cwd" => "/a",
        "text" => "",
        "agent" => String.duplicate("a", 17)
      },
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "relative/x", "text" => ""},
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/a\nb", "text" => ""},
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/a", "text" => "nul\u0000"},
      %{
        "t" => "new",
        "v" => 1,
        "sid" => sid,
        "cwd" => "/a",
        "text" => String.duplicate("x", 16_385)
      },
      %{"t" => "new", "v" => 1, "sid" => sid, "cwd" => "/a"},
      %{"t" => "push", "v" => 1, "platform" => "android", "token" => "abc:DEF-123_x"},
      %{"t" => "push", "v" => 1, "platform" => "ios", "token" => "has space"},
      %{"t" => "push", "v" => 1, "platform" => "web", "token" => "abc"},
      %{"t" => "push", "v" => 1, "platform" => "ios", "token" => ""},
      %{"t" => "push", "v" => 1, "platform" => "ios", "token" => "é"},
      %{"t" => "push", "v" => 1, "platform" => "ios", "token" => String.duplicate("a", 4097)}
    ]

    checks =
      for frame <- candidates do
        %{
          "frame" => frame,
          "list" => Directory.list?(frame),
          "resume" => ok(Directory.resume_sid(frame)),
          "new" => ok(Directory.new_request(frame)),
          "push" => ok(Directory.push_request(frame))
        }
      end

    sids =
      for s <- [
            sid,
            "0b6f5d1e",
            "0b6f5d1",
            "-0b6f5d1e",
            "0B6F5D1E",
            "0b6f5d1e x",
            "ses_3f9a1c2b7e0dZq4Kx8mNpR",
            "_ses_3f9a1c",
            "ses_3f9a.1c",
            String.duplicate("a", 64),
            String.duplicate("a", 65)
          ],
          do: %{"sid" => s, "ok" => Directory.sid?(s)}

    %{
      "frames" => frames |> JSON.encode!() |> JSON.decode!(),
      "checks" => checks,
      "sids" => sids
    }
  end

  defp ok({:ok, value}) when is_map(value), do: value |> JSON.encode!() |> JSON.decode!()
  defp ok({:ok, value}), do: value
  defp ok(:error), do: nil

  # mac_host.json as Mix.Portal.Host writes it (v2) and as it was (v1).
  defp config do
    link = link()

    v2 =
      JSON.encode!(%{
        v: 2,
        link: Link.format(link),
        name: "Studio",
        secret: b64(seed()),
        fallbacks: ["wss://fallback.example.com"]
      })

    v1 = JSON.encode!(%{v: 1, link: Link.format(link), name: "Old Mac", secret: b64(seed())})

    tmp = Path.join(System.tmp_dir!(), "omp-plugin-vectors-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    path = Path.join(tmp, "mac_host.json")

    parsed =
      for text <- [v2, v1] do
        File.write!(path, text)
        System.put_env("PORTAL_HOST_CONFIG", path)
        {:ok, c} = Host.load_config()

        %{
          "text" => text,
          "link" => link_json(c.link),
          "name" => c.name,
          "public" => b64(c.public_key),
          "fallbacks" => c.fallbacks
        }
      end

    System.delete_env("PORTAL_HOST_CONFIG")
    File.rm_rf!(tmp)
    parsed
  end

  defp tokens do
    tokens =
      %{}
      |> Push.add_token(room(), :android, "fcm-fake-1", 1_000)
      |> Push.add_token(room(), :ios, "apns-fake-2", 2_000)
      |> Push.add_token("Other_Room-0123", :ios, "apns-fake-3", 3_000)

    tmp = Path.join(System.tmp_dir!(), "omp-plugin-tokens-#{System.unique_integer([:positive])}")
    path = Path.join(tmp, "push_tokens.json")
    :ok = Push.save_tokens(path, tokens)
    text = File.read!(path)
    loaded = Push.load_tokens(path)
    File.rm_rf!(tmp)

    %{
      "text" => text,
      "loaded" =>
        Map.new(loaded, fn {room, entries} ->
          {room, Enum.map(entries, &Map.update!(&1, :platform, fn p -> Atom.to_string(p) end))}
        end)
    }
  end

  defp truncate do
    for {text, max} <- [
          {"short", 10},
          {"exactly ten", 11},
          {"this is longer than ten", 10},
          {"ééééé", 6},
          {"ééééé", 7},
          {"a😀😀😀", 8},
          {"日本語のテキスト", 10}
        ],
        do: %{"text" => text, "max" => max, "out" => Push.truncate(text, max)}
  end

  defp notices do
    hosts = [
      %{"sessionId" => "a-1", "busy" => false, "inputRequired" => false, "sessionName" => "One"},
      %{"sessionId" => "a-2", "busy" => true, "inputRequired" => true, "cwd" => "/x/two"},
      %{"sessionId" => "a-3", "busy" => false, "inputRequired" => true},
      %{"sessionId" => "a-4", "busy" => true, "inputRequired" => false}
    ]

    before = %{
      "a-1" => %{busy: true, input: false},
      "a-2" => %{busy: true, input: false},
      "a-3" => %{busy: true, input: true},
      "a-9" => %{busy: true, input: false}
    }

    {events, states} = Notices.transitions(before, hosts)

    %{
      "transitions" => %{
        "before" => before |> JSON.encode!() |> JSON.decode!(),
        "hosts" => hosts,
        "events" =>
          Enum.map(events, fn {kind, host} -> [Atom.to_string(kind), host["sessionId"]] end),
        "states" => states |> JSON.encode!() |> JSON.decode!()
      },
      "clean" =>
        for(
          {text, max} <- [
            {"  plain  ", 100},
            {"line\none\r\ttab\u0007bell", 100},
            {"\u202Eevil\u200B", 100},
            {"long text here", 5},
            {"👍🏽👍🏽👍🏽", 2}
          ],
          do: %{"text" => text, "max" => max, "out" => Notices.clean(text, max)}
        ),
      "titles" =>
        for(
          {name, cwd} <- [
            {"Name", "/x/y"},
            {"  ", "/x/y"},
            {nil, "/x/y/"},
            {nil, nil},
            {nil, "/"}
          ],
          do: %{"name" => name, "cwd" => cwd, "out" => Notices.title(name, cwd)}
        ),
      "bodies" => %{"done" => Notices.body(:done), "input" => Notices.body(:input)}
    }
  end

  @doc "A push relay request for each payload, as Mix.Portal.Push sends it."
  def relay_requests do
    {:ok, server} =
      Bandit.start_link(
        plug: {Portal.Test.PushRelay.Router, {self(), %{}}},
        ip: :loopback,
        port: 0,
        startup_log: false
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    System.put_env("PORTAL_PUSH_RELAY", "http://localhost:#{port}/portal/push")

    payloads = [
      %{
        title: "Fix the relay",
        body: "finished · Studio",
        data: %{"machine" => room(), "sid" => "01a18de2", "kind" => "done", "notice" => "1-1"}
      },
      %{
        title: String.duplicate("T", 250),
        body: String.duplicate("é", 700),
        data: %{
          "machine" => String.duplicate("m", 300),
          "sid" => "",
          "kind" => "agent",
          "notice" => "2-2",
          "extra" => "dropped"
        }
      },
      %{
        title: "quotes",
        body: String.duplicate("\"\\\u0001", 400),
        data: %{"machine" => room(), "sid" => "", "kind" => "agent", "notice" => "3-3"}
      }
    ]

    for {payload, i} <- Enum.with_index(payloads) do
      platform = if rem(i, 2) == 0, do: :android, else: :ios
      :ok = Push.send("fake-token-#{i}", platform, payload, %{platform => :relay})

      receive do
        {:relay_push, json} ->
          %{
            "platform" => Atom.to_string(platform),
            "token" => "fake-token-#{i}",
            "payload" => payload |> JSON.encode!() |> JSON.decode!(),
            "request" => json
          }
      after
        2_000 -> raise "no relay request"
      end
    end
  end

  @doc "Frames sealed by Wire.encode/3 (random IVs) and what they open to."
  def envelopes do
    for {frame, peer} <- [{Directory.list_frame(), 0}, {Directory.resume_frame("0b6f5d1e"), 7}] do
      %{
        "key" => b64(room_key()),
        "peer" => peer,
        "frame" => frame |> JSON.encode!() |> JSON.decode!(),
        "bytes" => b64(Wire.encode(frame, room_key(), peer))
      }
    end
  end

  def write do
    data =
      deterministic()
      |> Map.put("relay_requests", relay_requests())
      |> Map.put("envelopes", envelopes())
      |> Map.put("words", "priv/words/bip39_english.txt")

    json = data |> JSON.encode!() |> :json.decode() |> :json.format() |> IO.iodata_to_binary()
    File.write!(path(), json <> "\n")
    IO.puts("Wrote #{Path.relative_to_cwd(path())}")
  end
end

if System.get_env("OMP_PLUGIN_VECTORS_NO_WRITE") != "1", do: Portal.OmpPluginVectors.write()
