defmodule Mix.Tasks.Portal.PairTest do
  # async: false: Mix.shell/1 and the environment are global.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Portal.Pair
  alias Portal.Collab.Directory

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    System.put_env("PORTAL_HOST_CONFIG", Path.join(tmp, "mac_host.json"))
    System.delete_env("PORTAL_RELAY")
    System.delete_env("PORTAL_RELAY_FALLBACK")

    on_exit(fn ->
      Mix.shell(shell)
      System.delete_env("PORTAL_HOST_CONFIG")
      System.delete_env("PORTAL_RELAY")
      System.delete_env("PORTAL_RELAY_FALLBACK")
    end)
  end

  defp pair(args) do
    Pair.run(args)
    info = shell_info()

    [code] =
      info
      |> Enum.flat_map(&Regex.scan(~r/portal:\/\/mac\S+/, &1))
      |> List.flatten()
      |> Enum.uniq()

    {:ok, pairing} = Directory.from_text(code)
    {Enum.join(info, "\n"), pairing}
  end

  defp shell_info do
    receive do
      {:mix_shell, :info, [text]} -> [text | shell_info()]
    after
      0 -> []
    end
  end

  test "the same code every time; --new makes another and says phones must pair again" do
    {shown, first} = pair(["--name", "Studio"])
    assert first.name == "Studio"
    assert shown =~ "secret"
    assert shown =~ "mix portal.host"
    refute shown =~ "pair them again"

    {_shown, again} = pair([])
    assert again == first

    {shown, rotated} = pair(["--new"])
    assert rotated.name == "Studio"
    assert rotated.link.room_id != first.link.room_id
    assert rotated.public_key != first.public_key
    assert shown =~ "pair them again"
    assert shown =~ "(/collab)"
  end

  # Under :test the QR is stood in for by the code as text (`Mix.Portal.QR`),
  # so the code shows once without --text: the QR's.
  test "prints the check words; the code as text only with --text" do
    {shown, pairing} = pair([])
    words = Directory.check_words(pairing.link, pairing.public_key)
    check = "Check words: #{Enum.join(words, " · ")}"
    assert shown =~ check
    assert [_qr] = Regex.scan(~r/portal:\/\/mac/, shown)
    refute shown =~ "Code: portal://mac"

    {shown, again} = pair(["--text"])
    assert again == pairing
    assert shown =~ check
    assert [_qr, _text] = Regex.scan(~r/portal:\/\/mac/, shown)
    assert shown =~ "Code: portal://mac"
  end

  test "omp's relay and no fallback by default; --fallback adds one to the code, in the same room" do
    {shown, first} = pair([])
    assert first.link.ws_url =~ "wss://my.omp.sh/r/"
    assert first.fallbacks == []
    assert shown =~ "Relay: my.omp.sh\n"

    {shown, backed} = pair(["--fallback", "wss://backup.example"])
    assert backed.link == first.link
    assert backed.fallbacks == ["wss://backup.example"]
    assert shown =~ "Relay: my.omp.sh (fallback backup.example)"
    assert shown =~ "pair them again so they know the fallbacks too"

    {_shown, again} = pair([])
    assert again == backed

    {_shown, none} = pair(["--no-fallback"])
    assert none.fallbacks == []
    assert none.link == first.link

    assert_raise Mix.Error, ~r/A relay must be wss:\/\//, fn ->
      Pair.run(["--fallback", "ws://evil.example"])
    end
  end

  test "another relay is a new room, and says phones must pair again" do
    {_shown, first} = pair([])

    System.put_env("PORTAL_RELAY", "wss://relay.yourdomain")
    {shown, moved} = pair([])
    assert moved.link.ws_url =~ "wss://relay.yourdomain/r/"
    assert moved.link.room_id != first.link.room_id
    assert moved.public_key == first.public_key
    assert shown =~ "moved to the relay relay.yourdomain"
    assert shown =~ "pair them again"
    assert shown =~ "Relay: relay.yourdomain\n"

    # The flag beats the environment.
    {_shown, back} = pair(["--relay", "wss://my.omp.sh"])
    assert back.link.ws_url =~ "wss://my.omp.sh/r/"
  end
end
