defmodule Portal.Collab.LinkTest do
  use ExUnit.Case, async: true

  alias Portal.Collab.Link

  @room "r97fLk1aByFU-V1Ll0UrcQ"
  @key :binary.copy(<<7>>, 32)
  @token :binary.copy(<<9>>, 16)

  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  describe "parse/1" do
    test "a bare <room>.<key> is a view-only link on the default relay" do
      assert {:ok,
              %Link{
                ws_url: "wss://my.omp.sh/r/" <> @room,
                room_id: @room,
                key: @key,
                write_token: nil
              } = link} =
               Link.parse("#{@room}.#{b64(@key)}")

      refute Link.writable?(link)
    end

    test "a 48-byte secret is the key followed by the write token" do
      assert {:ok, %Link{key: @key, write_token: @token} = link} =
               Link.parse("#{@room}.#{b64(@key <> @token)}")

      assert Link.writable?(link)
    end

    test "the browser link omp prints: the fragment holds the link" do
      assert {:ok, %Link{room_id: @room, ws_url: "wss://my.omp.sh/r/" <> @room}} =
               Link.parse("https://my.omp.sh/#{"#"}#{@room}.#{b64(@key)}")
    end

    test "a separate web UI wrapping a custom relay link" do
      assert {:ok, %Link{ws_url: "wss://relay.example.com/r/" <> @room}} =
               Link.parse("https://web.example/collab/#relay.example.com/r/#{@room}.#{b64(@key)}")
    end

    test "legacy forms: # separators, the key in the fragment, and %23" do
      for text <- [
            "#{@room}##{b64(@key)}",
            "relay.example.com/r/#{@room}##{b64(@key)}",
            "https://my.omp.sh/#{"#"}#{@room}%23#{b64(@key)}"
          ] do
        assert {:ok, %Link{room_id: @room, key: @key}} = Link.parse(text), text
      end
    end

    test "scheme-less and https relay links become wss, keeping non-default ports" do
      assert {:ok, %Link{ws_url: "wss://relay.example.com:8443/r/" <> @room}} =
               Link.parse("relay.example.com:8443/r/#{@room}.#{b64(@key)}")

      assert {:ok, %Link{ws_url: "wss://relay.example.com/r/" <> @room}} =
               Link.parse("https://relay.example.com/r/#{@room}.#{b64(@key)}")
    end

    test "plain ws is only for localhost" do
      assert {:ok, %Link{ws_url: "ws://localhost:7466/r/" <> @room}} =
               Link.parse("ws://localhost:7466/r/#{@room}.#{b64(@key)}")

      assert {:error, "A collab link must be wss://" <> _} =
               Link.parse("ws://relay.example.com/r/#{@room}.#{b64(@key)}")
    end

    test "refuses keys of the wrong size, missing keys and paths without a room" do
      assert {:error, "That collab link's key is damaged" <> _} =
               Link.parse("#{@room}.#{b64(<<1, 2, 3>>)}")

      assert {:error, "That collab link is missing its key."} =
               Link.parse("wss://my.omp.sh/r/#{@room}")

      assert {:error, _} = Link.parse("wss://my.omp.sh/rooms/#{@room}.#{b64(@key)}")
    end
  end

  describe "format/1" do
    test "round-trips the compact forms omp prints" do
      for text <- [
            "#{@room}.#{b64(@key)}",
            "#{@room}.#{b64(@key <> @token)}",
            "relay.example.com:8443/r/#{@room}.#{b64(@key)}",
            "ws://localhost:7466/r/#{@room}.#{b64(@key)}"
          ] do
        {:ok, link} = Link.parse(text)
        assert Link.format(link) == text
      end
    end
  end

  describe "from_text/1" do
    test "reads an portal://collab wrapper" do
      inner = "#{@room}.#{b64(@key <> @token)}"
      assert {:ok, %Link{room_id: @room, write_token: @token}} = Link.from_text(Link.wrap(inner))
    end

    test "an portal://collab code without a valid link is refused with a sentence" do
      assert {:error, "That Portal collab code has no link in it."} =
               Link.from_text("portal://collab?x=1")

      assert {:error, _} = Link.from_text(Link.wrap("nope"))
    end

    test "leaves other codes to the other parsers" do
      for text <- [
            "portal://login?c=a/r/b",
            "portal://handoff?id=1&p=1",
            "hello there",
            "https://example.com/page"
          ] do
        assert Link.from_text(text) == :not_collab, text
      end
    end
  end

  describe "Portal.Links.handle/1" do
    test "omp's links and portal://collab both come back as {:collab, link}" do
      bare = "#{@room}.#{b64(@key <> @token)}"

      for text <- [bare, "https://my.omp.sh/#" <> bare, Link.wrap(bare)] do
        assert {:collab, %Link{room_id: @room, write_token: @token}} = Portal.Links.handle(text),
               text
      end

      assert {:error, "That collab link's key is damaged" <> _} =
               Portal.Links.handle("#{@room}.#{b64(<<1>>)}")
    end
  end

  describe "relay_url/1" do
    test "any wss host is a relay; ws only on localhost; the origin comes back" do
      assert Link.relay_url("wss://relay.yourdomain") == {:ok, "wss://relay.yourdomain"}

      assert Link.relay_url(" https://relay.yourdomain:8443/ ") ==
               {:ok, "wss://relay.yourdomain:8443"}

      assert Link.relay_url("wss://my.omp.sh:443") == {:ok, "wss://my.omp.sh"}
      assert Link.relay_url("ws://localhost:4000") == {:ok, "ws://localhost:4000"}
      assert Link.relay_url("ws://127.0.0.1:4000") == {:ok, "ws://127.0.0.1:4000"}

      assert {:error, "A relay must be wss://" <> _} = Link.relay_url("ws://relay.yourdomain")

      for bad <- [
            "relay.yourdomain",
            "wss://relay.yourdomain/r/room",
            "wss://a@relay.x",
            "ftp://x"
          ],
          do: assert({:error, "A relay is wss://host" <> _} = Link.relay_url(bad))
    end

    test "a link moves to another relay with the same room and key" do
      {:ok, link} = Link.parse("relay.yourdomain/r/#{@room}.#{b64(@key)}")
      assert Link.relay(link) == "wss://relay.yourdomain"

      moved = Link.on_relay(link, "wss://my.omp.sh")
      assert %Link{room_id: @room, key: @key, ws_url: "wss://my.omp.sh/r/" <> @room} = moved
      assert Link.parse(Link.format(moved)) == {:ok, moved}
    end
  end
end
