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

    on_exit(fn ->
      Mix.shell(shell)
      System.delete_env("PORTAL_HOST_CONFIG")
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
end
