defmodule Mix.Portal.PushTest do
  use ExUnit.Case, async: true

  alias Mix.Portal.Push

  @moduletag :tmp_dir

  test "tokens: newest first, each once, at most 10 per room" do
    tokens =
      Enum.reduce(1..12, %{}, fn n, tokens ->
        Push.add_token(tokens, "room-a", :android, "tok-#{n}", n)
      end)

    assert Enum.map(tokens["room-a"], & &1.token) == Enum.map(12..3//-1, &"tok-#{&1}")

    # The same token again moves to the front, seen now, and doesn't grow the list.
    tokens = Push.add_token(tokens, "room-a", :android, "tok-5", 100)
    assert [%{token: "tok-5", seen: 100, platform: :android} | rest] = tokens["room-a"]
    assert Enum.map(rest, & &1.token) == Enum.map([12, 11, 10, 9, 8, 7, 6, 4, 3], &"tok-#{&1}")

    # Rooms are apart.
    tokens = Push.add_token(tokens, "room-b", :ios, "tok-5", 101)
    assert [%{token: "tok-5", platform: :ios}] = tokens["room-b"]

    tokens = Push.drop_token(tokens, "room-a", "tok-5")
    assert tokens["room-a"] == rest
    assert [_] = tokens["room-b"]
    assert Push.drop_token(tokens, "room-c", "tok-1") == tokens
  end

  test "tokens are saved readable by this user only, and read back", %{tmp_dir: tmp} do
    path = Path.join([tmp, "conf", "push_tokens.json"])
    assert Push.load_tokens(path) == %{}

    tokens =
      %{}
      |> Push.add_token("room-a", :android, "tok-1", 1)
      |> Push.add_token("room-a", :ios, "tok-2", 2)

    assert Push.save_tokens(path, tokens) == :ok
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    assert Push.load_tokens(path) == tokens

    # A room left without tokens isn't kept.
    assert Push.save_tokens(path, %{"room-a" => []}) == :ok
    assert Push.load_tokens(path) == %{}

    File.write!(path, "{")
    assert Push.load_tokens(path) == %{}
  end

  test "credentials: a complete file per platform, nothing else", %{tmp_dir: tmp} do
    assert Push.credentials(tmp) == %{}

    File.write!(Path.join(tmp, "fcm-service-account.json"), JSON.encode!(%{project_id: "p"}))
    File.write!(Path.join(tmp, "apns.json"), JSON.encode!(%{key_id: "K", team_id: "T"}))
    assert Push.credentials(tmp) == %{}

    File.write!(
      Path.join(tmp, "fcm-service-account.json"),
      JSON.encode!(%{project_id: "portal-1", client_email: "a@b", private_key: "pem"})
    )

    apns = %{
      key_id: "KEY123",
      team_id: "TEAM45",
      bundle_id: "com.genericjam.portal",
      key_file: "AuthKey_KEY123.p8",
      env: "production"
    }

    File.write!(Path.join(tmp, "apns.json"), JSON.encode!(apns))
    # The key file it names must exist.
    assert Map.keys(Push.credentials(tmp)) == [:android]

    File.write!(Path.join(tmp, "AuthKey_KEY123.p8"), "pem")

    assert Push.credentials(tmp) == %{
             android: [
               project_id: "portal-1",
               service_account_key: Path.join(tmp, "fcm-service-account.json")
             ],
             ios: [
               key_id: "KEY123",
               team_id: "TEAM45",
               bundle_id: "com.genericjam.portal",
               key_file: Path.join(tmp, "AuthKey_KEY123.p8"),
               env: :production
             ]
           }
  end

  test "a token the push service says is gone is dead; other failures aren't" do
    assert Push.dead?(:device_token_not_found)
    assert Push.dead?(:device_token_expired)
    assert Push.dead?({:apns_error, "BadDeviceToken"})
    assert Push.dead?({:apns_error, "Unregistered"})

    assert Push.dead?(
             {:fcm_error, 400, "The registration token is not a valid FCM registration token"}
           )

    refute Push.dead?(:auth_failed)
    refute Push.dead?({:apns_error, "TooManyRequests"})
    refute Push.dead?({:fcm_error, 400, "Invalid JSON payload received."})
    refute Push.dead?({:fcm_error, 503, "Unavailable"})
  end

  test "a failure is described without the token" do
    reason = {:unexpected_status, 500, "bad token tok-secret-1"}
    refute Push.describe(reason, "tok-secret-1") =~ "tok-secret-1"

    assert Push.describe({:apns_error, "TooManyRequests"}, "a1b2c3") ==
             "APNs said TooManyRequests"
  end
end
