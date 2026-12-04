defmodule Mix.Tasks.Portal.PushTest do
  # async: false: the environment and the app env are global.
  use ExUnit.Case, async: false

  alias Mix.Portal.Host
  alias Mix.Portal.Push
  alias Mix.Tasks.Portal.Push, as: PushTask
  alias Portal.Test.PushRelay

  @moduletag :tmp_dir

  # The push sender: answers what `answers` says for a token (`:ok` else).
  defmodule FakePush do
    @moduledoc false
    def available, do: Application.get_env(:portal, :fake_push).available

    def send(token, platform, payload) do
      fake = Application.get_env(:portal, :fake_push)
      Kernel.send(fake.pid, {:fake_push, token, platform, payload})
      Map.get(fake.answers, token, :ok)
    end
  end

  setup %{tmp_dir: tmp} do
    System.put_env("PORTAL_HOST_CONFIG", Path.join([tmp, "conf", "mac_host.json"]))
    System.put_env("PORTAL_PUSH_DIR", Path.join(tmp, "push"))
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      System.delete_env("PORTAL_HOST_CONFIG")
      System.delete_env("PORTAL_PUSH_DIR")
      Application.delete_env(:portal, :push_sender)
      Application.delete_env(:portal, :fake_push)
      Mix.shell(Mix.Shell.IO)
    end)

    {:ok, config} = Host.ensure_config(name: "Studio")
    %{config: config, path: Push.tokens_path(Host.config_path())}
  end

  defp output do
    receive do
      {:mix_shell, :info, [line]} -> [line | output()]
    after
      0 -> []
    end
  end

  test "shows the credentials and how many phones each pairing has, never a token",
       %{config: config, path: path} do
    tokens =
      %{}
      |> Push.add_token(config.link.room_id, :android, "tok-a1", 1)
      |> Push.add_token(config.link.room_id, :ios, "tok-i1", 2)
      |> Push.add_token(config.link.room_id, :android, "tok-a2", 3)
      |> Push.add_token("old-room", :android, "tok-old", 4)

    :ok = Push.save_tokens(path, tokens)

    PushTask.run([])
    lines = output()

    assert lines == [
             "Push credentials in #{Push.dir()}, push relay: off",
             "  Android (FCM): no",
             "  iOS (APNs): no",
             "Phones of this pairing: 2 android, 1 ios",
             "Phones of an older pairing: 1 android, 0 ios"
           ]

    refute Enum.join(lines) =~ "tok-"
  end

  test "--test sends a test notification to every phone and says how each went",
       %{config: config, path: path} do
    room = config.link.room_id
    Application.put_env(:portal, :push_sender, FakePush)

    Application.put_env(:portal, :fake_push, %{
      pid: self(),
      available: [:android],
      answers: %{
        "tok-dead" => {:error, :device_token_not_found},
        "tok-busy" => {:error, {:fcm_error, 503, "tok-busy unavailable"}}
      }
    })

    tokens =
      %{}
      |> Push.add_token(room, :ios, "tok-ios", 1)
      |> Push.add_token(room, :android, "tok-busy", 2)
      |> Push.add_token(room, :android, "tok-dead", 3)
      |> Push.add_token(room, :android, "tok-ok", 4)

    :ok = Push.save_tokens(path, tokens)

    PushTask.run(["--test"])
    lines = output()

    assert Enum.take(lines, -4) == [
             "android phone 1: ok",
             "android phone 2: error: FCM doesn't know the token (dropped it)",
             "android phone 3: error: FCM said 503: <token> unavailable",
             "ios phone 4: skipped (no ios credentials, push relay off)"
           ]

    refute Enum.join(lines) =~ "tok-"

    assert_received {:fake_push, "tok-ok", :android, payload}

    assert payload == %{
             title: "Portal test",
             body: "push works · Studio",
             data: %{"machine" => room, "kind" => "test"}
           }

    assert Enum.map(Push.load_tokens(path)[room], & &1.token) == ["tok-ok", "tok-busy", "tok-ios"]
  end

  test "--test without credentials and with the relay off says so" do
    assert_raise Mix.Error, ~r/No push credentials and the push relay is off/, fn ->
      PushTask.run(["--test"])
    end
  end

  test "--test through the relay, for the platforms without credentials, drops a gone token",
       %{config: config, path: path} do
    room = config.link.room_id
    PushRelay.start(%{"tok-gone" => {410, %{error: "gone"}}})
    Application.put_env(:portal, :push_sender, FakePush)
    Application.put_env(:portal, :fake_push, %{pid: self(), available: [:android], answers: %{}})

    tokens =
      %{}
      |> Push.add_token(room, :ios, "tok-gone", 1)
      |> Push.add_token(room, :ios, "tok-ios", 2)
      |> Push.add_token(room, :android, "tok-android", 3)

    :ok = Push.save_tokens(path, tokens)

    PushTask.run(["--test"])
    lines = output()

    assert [_dir, "  Android (FCM): this Mac's credentials", "  iOS (APNs): the push relay" | _] =
             lines

    assert Enum.take(lines, -3) == [
             "android phone 1: ok",
             "ios phone 2: ok",
             "ios phone 3: error: the push relay says the token is gone (dropped it)"
           ]

    refute Enum.join(lines) =~ "tok-"
    assert_received {:fake_push, "tok-android", :android, _payload}
    assert_received {:relay_push, %{"token" => "tok-ios", "title" => "Portal test"}}
    assert Enum.map(Push.load_tokens(path)[room], & &1.token) == ["tok-android", "tok-ios"]
  end
end
