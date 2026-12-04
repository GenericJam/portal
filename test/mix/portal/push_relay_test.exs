defmodule Mix.Portal.PushRelayTest do
  # Pushes through a localhost push relay (Portal.Test.PushRelay).
  # async: false: the environment and the app env are global.
  use ExUnit.Case, async: false

  alias Mix.Portal.Push
  alias Portal.Test.PushRelay

  @moduletag :tmp_dir

  # This Mac's own sender, with credentials for `available`: answers what
  # `answers` says for a token (`:ok` else).
  defmodule FakeLocal do
    @moduledoc false
    def available, do: Application.get_env(:portal, :fake_push).available

    def send(token, platform, _payload) do
      fake = Application.get_env(:portal, :fake_push)
      Kernel.send(fake.pid, {:local_push, token, platform})
      Map.get(fake.answers, token, :ok)
    end
  end

  @data %{"machine" => "room-1", "sid" => "sid-1", "kind" => "finished", "notice" => "n-1"}
  @payload %{title: "Fix the parser", body: "finished · Studio", data: @data}

  setup %{tmp_dir: tmp} do
    # No credentials on this Mac.
    System.put_env("PORTAL_PUSH_DIR", tmp)

    on_exit(fn ->
      System.delete_env("PORTAL_PUSH_DIR")
      Application.delete_env(:portal, :push_sender)
      Application.delete_env(:portal, :fake_push)
    end)
  end

  defp local(available, answers) do
    Application.put_env(:portal, :push_sender, FakeLocal)

    Application.put_env(:portal, :fake_push, %{
      pid: self(),
      available: available,
      answers: answers
    })
  end

  test "without credentials, both platforms go through the relay" do
    PushRelay.start()

    assert Push.routes() == %{android: :relay, ios: :relay}
    assert Push.available() == [:android, :ios]
    routes = Push.start()
    assert routes == %{android: :relay, ios: :relay}

    payload = put_in(@payload.data["other"], "left out")
    assert Push.send("tok-a", :android, payload, routes) == :ok
    assert_received {:relay_push, json}

    assert json == %{
             "v" => 1,
             "platform" => "android",
             "token" => "tok-a",
             "title" => "Fix the parser",
             "body" => "finished · Studio",
             "data" => @data
           }

    assert Push.send(String.duplicate("ab", 32), :ios, @payload, routes) == :ok
    assert_received {:relay_push, %{"platform" => "ios"}}
  end

  test "text past the relay's limits is cut on a character boundary" do
    PushRelay.start()

    title = String.duplicate("é", 150)
    body = String.duplicate("a", 999) <> "€€"
    data = Map.put(@data, "sid", String.duplicate("ü", 200))

    payload = %{title: title, body: body, data: data}
    assert Push.send("tok-a", :android, payload, Push.start()) == :ok
    assert_received {:relay_push, json}

    assert json["title"] == String.duplicate("é", 98) <> "…"
    assert byte_size(json["title"]) <= 200
    assert json["body"] == String.duplicate("a", 997) <> "…"
    assert byte_size(json["data"]["sid"]) <= 256
    assert String.valid?(json["data"]["sid"])

    assert Push.truncate("short", 200) == "short"
    assert Push.truncate("aé€", 5) == "a…"
  end

  test "a request JSON's escapes would take past 8 KB has its body cut further" do
    PushRelay.start()

    escaped = fn n -> String.duplicate("\u0001", n) end
    data = Map.new(@data, fn {key, _value} -> {key, escaped.(256)} end)
    payload = %{title: escaped.(200), body: String.duplicate("\"", 1000), data: data}

    assert Push.send("tok-a", :android, payload, Push.start()) == :ok
    assert_received {:relay_push, json}

    assert byte_size(JSON.encode!(json)) <= 8192
    assert json["body"] =~ ~r/^"+…$/
    assert json["title"] == escaped.(200)
  end

  test "the routes are those of the start: credentials added later don't change them" do
    PushRelay.start()
    local([], %{})
    routes = Push.start()
    assert routes == %{android: :relay, ios: :relay}

    local([:ios], %{})
    assert Push.routes() == %{android: :relay, ios: :local}
    assert Push.send("tok-a", :ios, @payload, routes) == :ok
    assert_received {:relay_push, %{"token" => "tok-a"}}
    refute_received {:local_push, _token, _platform}
  end

  test "a 410 is a dead token; the relay's other refusals aren't" do
    answers = %{
      "tok-gone" => {410, %{error: "gone"}},
      "tok-busy" => {429, %{error: "rate_limited"}},
      "tok-bad" => {400, %{error: "invalid", reason: "token is not hex"}},
      "tok-up" => {502, %{error: "upstream", reason: "APNs said TooManyRequests"}},
      "tok-none" => {503, %{error: "unavailable"}},
      "tok-odd" => {500, %{}}
    }

    PushRelay.start(answers)

    results = for token <- Map.keys(answers), into: %{}, do: {token, send_ios(token)}

    assert results["tok-gone"] == {:error, {:relay, :gone}}
    assert Push.dead?(elem(results["tok-gone"], 1))

    for {token, {:error, reason}} <- Map.delete(results, "tok-gone") do
      refute Push.dead?(reason), "#{token}: #{inspect(reason)}"
    end

    assert Enum.map(Enum.sort(results), fn {token, {:error, r}} -> Push.describe(r, token) end) ==
             [
               "the push relay refused the push: token is not hex",
               "the push relay says too many pushes, try later",
               "the push relay says the token is gone",
               "the push relay can't push to this platform",
               "the push relay answered HTTP 500",
               "the push relay's push service failed: APNs said TooManyRequests"
             ]
  end

  test "a relay it can't reach is not a dead token" do
    # A port nothing listens on any more.
    PushRelay.start() |> Supervisor.stop()

    assert {:error, {:relay, {:unreachable, _why}} = reason} = send_ios("tok-a")
    refute Push.dead?(reason)
    refute Push.describe(reason, "tok-a") =~ "tok-a"
  end

  test "local credentials win; a BadDeviceToken from local APNs goes through the relay" do
    PushRelay.start(%{"tok-gone" => {410, %{error: "gone"}}})
    bad = {:error, {:apns_error, "BadDeviceToken"}}
    local([:ios], %{"tok-prod" => bad, "tok-gone" => bad})

    assert Push.routes() == %{android: :relay, ios: :local}

    assert send_ios("tok-dev") == :ok
    assert_received {:local_push, "tok-dev", :ios}
    refute_received {:relay_push, _json}

    assert send_ios("tok-prod") == :ok
    assert_received {:local_push, "tok-prod", :ios}
    assert_received {:relay_push, %{"token" => "tok-prod", "platform" => "ios"}}

    # The relay's answer is the one that counts.
    assert send_ios("tok-gone") == {:error, {:relay, :gone}}
  end

  test "PORTAL_PUSH_RELAY=off: no relay, only local credentials" do
    PushRelay.start()
    System.put_env("PORTAL_PUSH_RELAY", "off")

    assert Push.relay_url() == nil
    assert Push.routes() == %{}
    assert Push.start() == %{}
    assert {:error, {:relay, :off} = reason} = send_ios("tok-a")
    refute Push.dead?(reason)

    local([:ios], %{"tok-prod" => {:error, {:apns_error, "BadDeviceToken"}}})
    assert Push.available() == [:ios]
    assert send_ios("tok-prod") == {:error, {:apns_error, "BadDeviceToken"}}

    refute_received {:relay_push, _json}
  end

  test "the relay's URL: the environment's, else genericjam.com's" do
    System.delete_env("PORTAL_PUSH_RELAY")
    assert Push.relay_url() == "https://genericjam.com/portal/push"
    System.put_env("PORTAL_PUSH_RELAY", "http://localhost:1/push")
    assert Push.relay_url() == "http://localhost:1/push"
  after
    System.put_env("PORTAL_PUSH_RELAY", "off")
  end

  defp send_ios(token), do: Push.send(token, :ios, @payload, Push.start())
end
