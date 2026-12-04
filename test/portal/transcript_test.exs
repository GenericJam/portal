defmodule Portal.TranscriptTest do
  use ExUnit.Case, async: true

  alias Portal.Transcript

  defp user(id, text),
    do: %{"type" => "message", "id" => id, "message" => %{"role" => "user", "content" => text}}

  defp assistant(id, parts, extra \\ %{}) do
    %{
      "type" => "message",
      "id" => id,
      "message" => Map.merge(%{"role" => "assistant", "content" => parts}, extra)
    }
  end

  defp thinking(text), do: %{"type" => "thinking", "thinking" => text}
  defp text(text), do: %{"type" => "text", "text" => text}

  defp call(id, name, args),
    do: %{"type" => "toolCall", "id" => id, "name" => name, "arguments" => args}

  defp result(call_id, text, error \\ false) do
    %{
      "type" => "message",
      "id" => "r-" <> call_id,
      "message" => %{
        "role" => "toolResult",
        "toolCallId" => call_id,
        "toolName" => "x",
        "isError" => error,
        "content" => [%{"type" => "text", "text" => text}]
      }
    }
  end

  # A turn as omp writes it: think, three calls in two messages with their
  # results between, then the reply.
  defp turn do
    [
      user("1", "rename total"),
      assistant("2", [
        thinking("**Plan the rename**\n\nA plain rename will break matches."),
        call("c1", "grep", %{"pattern" => "total"})
      ]),
      result("c1", "lib/a.ex:3\nlib/b.ex:9\n\nlib/c.ex:1\nlib/d.ex:2\nlib/e.ex:5"),
      assistant("3", [
        call("c2", "edit", %{"path" => "lib/a.ex", "edits" => []}),
        call("c3", "bash", %{"command" => "mix test\n--seed 0"})
      ]),
      result("c2", "+2 -2"),
      result("c3", "1 failure", true),
      assistant("4", [text("Renamed it.")])
    ]
  end

  test "folds a turn into prompt, thinking, one tool group and the reply" do
    assert [
             %{id: "1:u", kind: :user, text: "rename total"},
             %{id: "2:0", kind: :thinking, preview: "Plan the rename"} = think,
             %{id: "tools:c1", kind: :tools, calls: calls} = tools,
             %{id: "4:0", kind: :assistant, text: "Renamed it."}
           ] = turn() |> Transcript.new() |> Transcript.chunks()

    assert think.text =~ "A plain rename will break matches."
    assert Transcript.tools_title(tools) == "3 tool calls"
    assert Transcript.tools_preview(tools) == "grep, edit, bash"
    assert Transcript.tools_failed(tools) == 1

    assert [
             %{
               name: "grep",
               summary: "total",
               result: %{lines: ["lib/a.ex:3", "lib/b.ex:9", "lib/c.ex:1"], more: 2, error: false}
             },
             %{name: "edit", summary: "lib/a.ex", result: %{lines: ["+2 -2"], more: 0}},
             %{name: "bash", summary: "mix test --seed 0", result: %{error: true}}
           ] = calls
  end

  test "thinking or a notice between calls starts a new group" do
    entries = [
      assistant("a", [call("c1", "read", %{"path" => "x"})]),
      result("c1", "ok"),
      assistant("b", [thinking("next"), call("c2", "read", %{"path" => "y"})])
    ]

    assert [%{id: "tools:c1"}, %{kind: :thinking}, %{id: "tools:c2"}] =
             entries |> Transcript.new() |> Transcript.chunks()
  end

  test "ids stay the same as entries are appended one at a time" do
    all = turn()
    whole = all |> Transcript.new() |> Transcript.chunks() |> Enum.map(& &1.id)

    {_t, seen} =
      Enum.reduce(all, {Transcript.new(), []}, fn entry, {t, seen} ->
        t = Transcript.append(t, entry)
        {t, seen ++ Enum.map(Transcript.chunks(t), & &1.id)}
      end)

    # Every id seen on the way is one the whole transcript has.
    assert seen |> Enum.uniq() |> Enum.sort() == Enum.sort(whole)
  end

  test "an entry appended keeps the chunks already there as they were" do
    t = turn() |> Enum.take(3) |> Transcript.new()
    before = Transcript.chunks(t)
    after_ = t |> Transcript.append(user("9", "more")) |> Transcript.chunks()
    assert Enum.take(after_, length(before)) == before
  end

  test "the thinking duration comes from the message's start and its entry's time" do
    entry =
      assistant("d", [thinking("hmm"), call("c1", "read", %{})], %{"timestamp" => 1_000_000})
      |> Map.put(
        "timestamp",
        DateTime.from_unix!(1_012_500, :millisecond) |> DateTime.to_iso8601()
      )

    assert [%{kind: :thinking, duration: 12_500}, _] =
             [entry] |> Transcript.new() |> Transcript.chunks()

    # With a reply in the same message the span isn't the thinking's.
    with_text = %{
      entry
      | "message" => %{entry["message"] | "content" => [thinking("hmm"), text("hi")]}
    }

    assert [%{duration: nil}, _] = [with_text] |> Transcript.new() |> Transcript.chunks()

    # A missing or zero start: no duration.
    assert [%{duration: nil}] =
             [
               assistant("e", [thinking("hmm")], %{"timestamp" => 0})
               |> Map.put("timestamp", "2026-01-01T00:00:00Z")
             ]
             |> Transcript.new()
             |> Transcript.chunks()

    assert Transcript.format_duration(12_500) == "12s"
    assert Transcript.format_duration(184_000) == "3m 4s"
    assert Transcript.format_duration(3_720_000) == "1h 2m"
  end

  test "the live state: a running call leaves its group, the stream comes last" do
    entries = [
      assistant("a", [
        call("c1", "grep", %{"pattern" => "x"}),
        call("c2", "bash", %{"command" => "mix test"})
      ])
    ]

    running = [%{id: "c2", name: "bash", arguments: %{"command" => "mix test"}, started: 1_000}]

    assert [
             %{id: "tools:c1", calls: [%{id: "c1"}]},
             %{id: "run:c2", kind: :running, name: "bash", summary: "mix test", elapsed: 14_000},
             %{id: "stream", kind: :assistant, text: "Work"}
           ] =
             entries
             |> Transcript.new()
             |> Transcript.chunks(%{running: running, now: 15_000, streaming: "Work"})

    # The only call running: the group isn't shown at all.
    running = [%{id: "c1", name: "grep", arguments: %{}, started: 0}]
    t = Transcript.new([assistant("b", [call("c1", "grep", %{})])])
    assert [%{kind: :running}] = Transcript.chunks(t, %{running: running, now: 0})
  end

  test "notices, asides, compactions, model changes, errors and images" do
    entries = [
      %{
        "type" => "message",
        "id" => "u",
        "message" => %{
          "role" => "user",
          "content" => [
            text("look"),
            %{"type" => "image", "data" => "x", "mimeType" => "image/png"}
          ]
        }
      },
      %{"type" => "custom_message", "customType" => "remote.notice", "content" => "k joined"},
      %{"type" => "custom_message", "customType" => "remote.error", "content" => "boom"},
      %{
        "type" => "custom_message",
        "id" => "s",
        "customType" => "remote.aside",
        "content" => "aside"
      },
      %{"type" => "compaction", "id" => "k", "tokensBefore" => 9000},
      %{"type" => "model_change", "id" => "m", "model" => "openai/gpt-6"},
      assistant("x", [], %{"errorMessage" => "overloaded"}),
      assistant("y", [text("partial")], %{"stopReason" => "aborted"})
    ]

    assert [
             %{kind: :user, text: "look", images: 1},
             %{id: "n1:c", kind: :notice, level: :info, text: "k joined"},
             %{id: "n2:c", kind: :notice, level: :error, text: "boom"},
             %{id: "s:c", kind: :notice, level: :aside},
             %{kind: :notice, text: "context compacted · 9000 tokens before"},
             %{kind: :notice, text: "model · openai/gpt-6"},
             %{id: "x:error", kind: :notice, level: :error, text: "overloaded"},
             %{kind: :assistant, text: "partial"},
             %{id: "y:error", level: :info, text: "stopped"}
           ] = entries |> Transcript.new() |> Transcript.chunks()
  end

  test "a result without its call shows as a call of its own" do
    assert [%{id: "tools:gone", calls: [%{name: "x", result: %{lines: ["out"]}}]}] =
             [result("gone", "out")] |> Transcript.new() |> Transcript.chunks()
  end

  test "argument summaries are one clipped line" do
    assert Transcript.summary(%{"command" => "a\n  b"}) == "a b"
    assert Transcript.summary(%{"n" => 1}) == ~s({"n":1})
    assert Transcript.summary(%{}) == ""
    assert Transcript.summary(nil) == ""
    long = Transcript.summary(%{"path" => String.duplicate("x", 500)})
    assert String.length(long) == 160
    assert String.ends_with?(long, "…")
  end

  test "the tail keeps the newest chunks and counts the rest" do
    t = Transcript.new(for i <- 1..5_000, do: user("#{i}", "p#{i}"))
    assert {4_800, shown} = Transcript.tail(t, %{}, 200)
    assert Enum.count(shown) == 200
    assert List.last(shown).id == "5000:u"
    assert hd(shown).id == "4801:u"
  end
end
