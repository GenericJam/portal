defmodule Mix.Portal.NoticesTest do
  use ExUnit.Case, async: true

  alias Mix.Portal.Notices

  @moduletag :tmp_dir

  defp host(sid, busy, input),
    do: %{"sessionId" => sid, "sessionName" => sid, "busy" => busy, "inputRequired" => input}

  test "a run that finished is done, a session that waits is input; first sight and gone are nothing" do
    {events, states} = Notices.transitions(nil, [host("a", true, false), host("b", true, false)])
    assert events == []

    hosts = [
      host("a", false, false),
      host("b", true, true),
      host("c", false, true),
      %{"busy" => false}
    ]

    {events, states} = Notices.transitions(states, hosts)
    assert [{:done, %{"sessionId" => "a"}}, {:input, %{"sessionId" => "b"}}] = events
    assert Map.keys(states) == ["a", "b", "c"]

    # Unchanged: nothing. A run that ends while the session waits isn't done,
    # and one that ends as it starts to wait is input only.
    {[], states} = Notices.transitions(states, hosts)
    {events, _states} = Notices.transitions(states, [host("b", false, true)])
    assert events == []

    {events, _states} =
      Notices.transitions(%{"d" => %{busy: true, input: false}}, [host("d", false, true)])

    assert [{:input, _}] = events
  end

  test "the spool's notes are read and deleted; malformed, oversize and old ones only deleted",
       %{tmp_dir: dir} do
    sid = "8c1f2a40-5b6e-4d7f-9a0b-1c2d3e4f5a6b"
    note = %{v: 1, sid: sid, cwd: "/Users/k/app", message: "Tests pass", at: 2_000}

    File.write!(Path.join(dir, "2.json"), JSON.encode!(note))

    File.write!(
      Path.join(dir, "1.json"),
      JSON.encode!(%{
        message: "  Need\nyou\u0007  ",
        title: String.duplicate("t", 201),
        at: 1_500
      })
    )

    File.write!(Path.join(dir, "bad.json"), "{")
    File.write!(Path.join(dir, "no-message.json"), JSON.encode!(%{at: 1_500}))
    File.write!(Path.join(dir, "old.json"), JSON.encode!(%{note | at: 999}))

    File.write!(
      Path.join(dir, "big.json"),
      JSON.encode!(%{note | message: String.duplicate("m", 17_000)})
    )

    # Still being written, or not a note.
    File.write!(Path.join(dir, ".3.json.tmp"), JSON.encode!(note))
    File.write!(Path.join(dir, "readme.txt"), "x")

    assert [first, second] = Notices.take(dir, 1_000)

    assert %{sid: nil, cwd: nil, message: "Need\nyou", at: 1_500, title: title} = first
    assert String.length(title) == 200

    assert second == %{
             sid: sid,
             cwd: "/Users/k/app",
             title: nil,
             message: "Tests pass",
             at: 2_000
           }

    assert Enum.sort(File.ls!(dir)) == [".3.json.tmp", "readme.txt"]
    assert Notices.take(dir, 0) == []
    assert Notices.take(Path.join(dir, "missing"), 0) == []
  end

  test "a long message is cut to 2000 characters", %{tmp_dir: dir} do
    File.write!(
      Path.join(dir, "1.json"),
      JSON.encode!(%{message: String.duplicate("é", 3_000), at: 1})
    )

    assert [%{message: message}] = Notices.take(dir, 0)
    assert String.length(message) == 2_000
  end

  test "a notification's title is the session's name, else its folder" do
    assert Notices.title("Fix the parser", "/Users/k/app") == "Fix the parser"
    assert Notices.title(nil, "/Users/k/app") == "app"
    assert Notices.title("  ", nil) == "omp"
  end
end
