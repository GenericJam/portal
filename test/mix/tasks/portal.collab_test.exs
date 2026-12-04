defmodule Mix.Tasks.Portal.CollabTest do
  # async: false: Mix.shell/1 and the environment are global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Portal.Collab, as: CollabTask
  alias Portal.Collab.Link

  @moduletag :tmp_dir

  @key :binary.copy(<<2>>, 32)
  @token :binary.copy(<<8>>, 16)

  defp b64(bin), do: Base.url_encode64(bin, padding: false)

  # A stand-in `omp` that answers `collab list` and `collab link` as omp
  # 18.12 does, and records each call.
  defp fake_omp(tmp, hosts) do
    log = Path.join(tmp, "calls")

    links =
      for {h, _} <- hosts, into: "" do
        id = h["instanceId"]

        """
          #{id}) if [ "$4" = "--view" ] || [ "$5" = "--view" ]; then
              echo '{"version":1,"instanceId":"#{id}","access":"view","url":"https://my.omp.sh/#room-#{id}-12345.#{b64(@key)}"}'
            else
              echo '{"version":1,"instanceId":"#{id}","access":"control","url":"https://my.omp.sh/#room-#{id}-12345.#{b64(@key <> @token)}"}'
            fi ;;
        """
      end

    script = """
    #!/bin/sh
    echo "$@" >> '#{log}'
    if [ "$2" = "list" ]; then
      cat <<'JSON'
    #{JSON.encode!(%{"version" => 1, "hosts" => Enum.map(hosts, &elem(&1, 0))})}
    JSON
      exit 0
    fi
    case "$3" in
    #{links}
    esac
    """

    path = Path.join(tmp, "omp")
    File.write!(path, script)
    File.chmod!(path, 0o755)
    System.put_env("PORTAL_OMP", path)
    log
  end

  setup do
    shell = Mix.shell()
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(shell)
      System.delete_env("PORTAL_OMP")
    end)
  end

  defp host(id, name, busy),
    do:
      {%{
         "instanceId" => id,
         "sessionName" => name,
         "cwd" => "/Users/k/code/#{id}",
         "model" => %{"provider" => "anthropic", "id" => "claude-opus"},
         "busy" => busy
       }, nil}

  defp run_task(args) do
    for _ <- 1..10, do: send(self(), {:mix_shell_input, :prompt, "\n"})
    capture_io(fn -> CollabTask.run(args) end)
    info = shell(:info)
    links = info |> Enum.flat_map(&Regex.scan(~r/portal:\/\/collab\S+/, &1)) |> List.flatten()
    {info, links}
  end

  defp shell(kind) do
    receive do
      {:mix_shell, ^kind, [text]} -> [text | shell(kind)]
    after
      0 -> []
    end
  end

  test "one QR per shared session, each an portal://collab link Portal joins", %{tmp_dir: tmp} do
    fake_omp(tmp, [host("aaa", "Fix the parser", true), host("bbb", "Docs", false)])
    {info, links} = run_task([])

    assert [a, b] = links
    assert {:ok, %Link{room_id: "room-aaa-12345", write_token: @token}} = Link.from_text(a)
    assert {:ok, %Link{room_id: "room-bbb-12345"}} = Link.from_text(b)

    shown = Enum.join(info, "\n")
    assert shown =~ "1. Fix the parser"
    assert shown =~ "/Users/k/code/aaa · anthropic/claude-opus · working"
    assert shown =~ "full control (prompts run on this Mac)"
    assert shown =~ "2. Docs"
  end

  test "--view asks omp for view-only links; a number picks one session", %{tmp_dir: tmp} do
    log = fake_omp(tmp, [host("aaa", "One", false), host("bbb", "Two", false)])
    {info, [link]} = run_task(["2", "--view"])

    assert {:ok, %Link{room_id: "room-bbb-12345", write_token: nil}} = Link.from_text(link)
    assert Enum.join(info) =~ "view only"
    assert File.read!(log) =~ "collab link bbb --json --view"
    refute File.read!(log) =~ "collab link aaa"
  end

  test "no shared session: says how to share one", %{tmp_dir: tmp} do
    fake_omp(tmp, [])
    assert_raise Mix.Error, ~r/run \/collab/, fn -> run_task([]) end
  end

  test "a number outside the list is refused", %{tmp_dir: tmp} do
    fake_omp(tmp, [host("aaa", "One", false)])
    assert_raise Mix.Error, ~r/from 1 to 1/, fn -> run_task(["3"]) end
  end
end
