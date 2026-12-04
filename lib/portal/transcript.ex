defmodule Portal.Transcript do
  @moduledoc """
  A session's transcript as the Live screen's chunks: what an omp terminal
  shows, folded the way the design folds it.

  It reads the entries `Portal.Collab.Translate.entry/1` produces, in order,
  and keeps the chunks newest first, so appending an entry touches only the
  end (`append/2`). `tail/3` adds the live state (the reply streaming in,
  the tools running now) and returns the newest chunks in reading order.

  Every chunk is a map with an `:id` and a `:kind`:

    * `:user`: a prompt, `:text` and `:images` (a count).
    * `:assistant`: a reply's `:text`, always shown, and its Markdown
      `:blocks` (`Portal.Markdown.parse/1`, parsed once, when the entry
      comes). The reply still streaming has the id `"stream"`.
    * `:thinking`: `:text`, a one-line `:preview` of the first thought and
      `:duration` (ms, or `nil` when the timestamps can't tell).
    * `:tools`: consecutive tool calls in one chunk, `:calls` in order, each
      `%{id, name, summary, result}`. `result` is `nil` until the call's
      `toolResult` arrives, then `%{lines, more, error}`.
    * `:running`: a tool running now, `:name`, `:summary`, `:elapsed` (ms).
    * `:notice`: `:level` (`:info`, `:error`, `:aside`) and `:text`.

  `:thinking` and `:tools` are collapsible (`collapsible?/1`). Their ids come
  from the entry id and the part's position, or from the first tool call's
  id, so they stay the same as entries stream in and across a new snapshot
  of the same session.
  """

  alias Portal.Collab.Translate
  alias Portal.Markdown

  defstruct rev: [], size: 0, calls: %{}, n: 0

  @type chunk :: %{
          required(:id) => String.t(),
          required(:kind) => atom(),
          optional(atom()) => term()
        }
  @type t :: %__MODULE__{
          rev: [chunk()],
          size: non_neg_integer(),
          calls: %{String.t() => String.t()},
          n: non_neg_integer()
        }

  @typedoc """
  The live state: the reply streamed so far (`nil` when none), the tools
  running (`%{id, name, arguments, started}`, `started` in the clock of
  `now`) and `now` (ms).
  """
  @type live :: %{
          optional(:streaming) => String.t() | nil,
          optional(:running) => [map()],
          optional(:now) => integer()
        }

  @summary_keys ~w(command cmd path file_path filePath file pattern query url glob prompt description)
  @max_line 160
  @result_lines 3

  @doc "A transcript of `entries`, oldest first."
  @spec new([map()]) :: t()
  def new(entries \\ []), do: Enum.reduce(entries, %__MODULE__{}, &append(&2, &1))

  @doc "The transcript with `entry` after the others."
  @spec append(t(), map()) :: t()
  def append(%__MODULE__{} = t, entry) do
    key = entry_key(entry, t.n)
    add(%{t | n: t.n + 1}, entry, key)
  end

  defp entry_key(%{"id" => id}, _n) when is_binary(id), do: id
  defp entry_key(_entry, n), do: "n#{n}"

  defp add(t, %{"type" => "message", "message" => %{"role" => "user"} = m}, key) do
    {text, images} = text_and_images(m["content"])
    push(t, %{id: "#{key}:u", kind: :user, text: text, images: images})
  end

  defp add(t, %{"type" => "message", "message" => %{"role" => "assistant"} = m} = e, key) do
    parts =
      if is_list(m["content"]),
        do: m["content"],
        else: [%{"type" => "text", "text" => Translate.text(m["content"])}]

    duration = thinking_duration(e, m, parts)

    t =
      parts
      |> Enum.with_index()
      |> Enum.reduce(t, fn {part, i}, t -> add_part(t, part, "#{key}:#{i}", duration) end)

    cond do
      is_binary(m["errorMessage"]) and m["errorMessage"] != "" ->
        push(t, %{id: "#{key}:error", kind: :notice, level: :error, text: m["errorMessage"]})

      m["stopReason"] == "aborted" ->
        push(t, %{id: "#{key}:error", kind: :notice, level: :info, text: "stopped"})

      true ->
        t
    end
  end

  defp add(t, %{"type" => "message", "message" => %{"role" => "toolResult"} = m}, key) do
    call_id = if is_binary(m["toolCallId"]) and m["toolCallId"] != "", do: m["toolCallId"]
    result = result(m)

    case call_id && Map.fetch(t.calls, call_id) do
      {:ok, group_id} ->
        %{t | rev: update_group(t.rev, group_id, call_id, result)}

      _ ->
        # A result whose call isn't in the transcript (trimmed away): shown
        # as a call of its own.
        name = Translate.label(m["toolName"]) || "tool"
        add_call(t, %{id: call_id || key, name: name, summary: "", result: result})
    end
  end

  defp add(t, %{"type" => "custom_message", "customType" => type, "content" => text}, key)
       when is_binary(text) do
    level =
      case type do
        "remote.error" -> :error
        "remote.notice" -> :info
        _ -> :aside
      end

    push(t, %{id: "#{key}:c", kind: :notice, level: level, text: text})
  end

  defp add(t, %{"type" => "compaction"} = e, key) do
    text =
      case e["tokensBefore"] do
        n when is_integer(n) -> "context compacted · #{n} tokens before"
        _ -> "context compacted"
      end

    push(t, %{id: "#{key}:c", kind: :notice, level: :info, text: text})
  end

  defp add(t, %{"type" => "model_change", "model" => model}, key) when is_binary(model),
    do: push(t, %{id: "#{key}:c", kind: :notice, level: :info, text: "model · " <> model})

  defp add(t, _entry, _key), do: t

  defp add_part(t, %{"type" => "thinking", "thinking" => text}, id, duration) do
    case String.trim(text) do
      "" ->
        t

      trimmed ->
        push(t, %{
          id: id,
          kind: :thinking,
          text: trimmed,
          preview: preview(trimmed),
          duration: duration
        })
    end
  end

  defp add_part(t, %{"type" => "text", "text" => text}, id, _duration) do
    case String.trim(text) do
      "" ->
        t

      trimmed ->
        push(t, %{id: id, kind: :assistant, text: trimmed, blocks: Markdown.parse(trimmed)})
    end
  end

  defp add_part(t, %{"type" => "toolCall"} = c, id, _duration) do
    call_id = if c["id"] != "", do: c["id"], else: id
    add_call(t, %{id: call_id, name: c["name"], summary: summary(c["arguments"]), result: nil})
  end

  defp add_part(t, %{"type" => "image", "mimeType" => mime}, id, _duration),
    do: push(t, %{id: id, kind: :notice, level: :aside, text: "image · " <> mime})

  defp add_part(t, _part, _id, _duration), do: t

  # A call joins the group at the end, if the end is one. Tool results show
  # inside the group, so they don't end it.
  defp add_call(%{rev: [%{kind: :tools} = group | rest]} = t, call) do
    group = %{group | calls: group.calls ++ [call]}
    %{t | rev: [group | rest], calls: Map.put(t.calls, call.id, group.id)}
  end

  defp add_call(t, call) do
    id = "tools:" <> call.id
    t = push(t, %{id: id, kind: :tools, calls: [call]})
    %{t | calls: Map.put(t.calls, call.id, id)}
  end

  # The group is almost always the newest chunk or close to it.
  defp update_group([%{id: id} = group | rest], id, call_id, result) do
    calls =
      Enum.map(group.calls, fn
        %{id: ^call_id} = call -> %{call | result: result}
        call -> call
      end)

    [%{group | calls: calls} | rest]
  end

  defp update_group([chunk | rest], id, call_id, result),
    do: [chunk | update_group(rest, id, call_id, result)]

  defp update_group([], _id, _call_id, _result), do: []

  defp push(t, chunk), do: %{t | rev: [chunk | t.rev], size: t.size + 1}

  @doc """
  The newest `limit` chunks (`:all` for every one) with the live state at
  the end: `{hidden, chunks}`, `hidden` the number of older chunks left out.
  A call that is running shows as a `:running` chunk, not in its group.
  """
  @spec tail(t(), live(), pos_integer() | :all) :: {non_neg_integer(), [chunk()]}
  def tail(%__MODULE__{} = t, live \\ %{}, limit \\ :all) do
    {hidden, shown} =
      if limit == :all or t.size <= limit,
        do: {0, t.rev},
        else: {t.size - limit, Enum.take(t.rev, limit)}

    running = Map.get(live, :running, [])
    now = Map.get(live, :now, 0)
    shown = without_running(shown, MapSet.new(running, & &1.id))

    live_chunks =
      Enum.map(running, fn r ->
        %{
          id: "run:" <> r.id,
          kind: :running,
          name: r.name,
          summary: summary(r.arguments),
          elapsed: max(now - r.started, 0)
        }
      end) ++ stream_chunk(live[:streaming])

    {hidden, Enum.reverse(shown, live_chunks)}
  end

  @doc "Every chunk, oldest first, with the live state at the end."
  @spec chunks(t(), live()) :: [chunk()]
  def chunks(t, live \\ %{}), do: t |> tail(live) |> elem(1)

  defp stream_chunk(text) when is_binary(text) and text != "",
    do: [%{id: "stream", kind: :assistant, text: text, blocks: Markdown.parse(text)}]

  defp stream_chunk(_), do: []

  defp without_running([%{kind: :tools} = group | rest] = chunks, running) do
    if MapSet.size(running) == 0 do
      chunks
    else
      case Enum.reject(group.calls, &MapSet.member?(running, &1.id)) do
        [] -> rest
        calls -> [%{group | calls: calls} | rest]
      end
    end
  end

  defp without_running(chunks, _running), do: chunks

  @doc "True for the chunks that fold (thinking and tool groups)."
  @spec collapsible?(chunk()) :: boolean()
  def collapsible?(%{kind: kind}), do: kind in [:thinking, :tools]

  @doc ~s|A tool group's heading: `"1 tool call"`, `"3 tool calls"`.|
  @spec tools_title(chunk()) :: String.t()
  def tools_title(%{calls: [_]}), do: "1 tool call"
  def tools_title(%{calls: calls}), do: "#{length(calls)} tool calls"

  @doc ~s|A tool group's folded preview: the tool names, `"grep, edit, edit"`.|
  @spec tools_preview(chunk()) :: String.t()
  def tools_preview(%{calls: calls}), do: Enum.map_join(calls, ", ", & &1.name)

  @doc "The number of calls in a tool group whose result is an error."
  @spec tools_failed(chunk()) :: non_neg_integer()
  def tools_failed(%{calls: calls}), do: Enum.count(calls, &match?(%{result: %{error: true}}, &1))

  @doc ~s|A duration as the transcript shows it: `"12s"`, `"3m 4s"`, `"1h 2m"`.|
  @spec format_duration(non_neg_integer()) :: String.t()
  def format_duration(ms) do
    s = div(ms, 1000)

    cond do
      s < 60 -> "#{s}s"
      s < 3600 -> "#{div(s, 60)}m #{rem(s, 60)}s"
      true -> "#{div(s, 3600)}h #{div(rem(s, 3600), 60)}m"
    end
  end

  @doc """
  One line for a tool call's arguments: the command, path, pattern or query
  when the call has one, else the arguments as JSON, clipped.
  """
  @spec summary(term()) :: String.t()
  def summary(%{} = args) do
    case Enum.find_value(@summary_keys, &string_arg(args[&1])) do
      nil -> if map_size(args) == 0, do: "", else: args |> JSON.encode!() |> one_line()
      text -> one_line(text)
    end
  end

  def summary(_args), do: ""

  defp string_arg(v) when is_binary(v) and v != "", do: v
  defp string_arg(_), do: nil

  # The first line of the first thought, without markdown emphasis.
  defp preview(text) do
    text
    |> :binary.split("\n")
    |> hd()
    |> String.trim()
    |> String.trim("*")
    |> String.trim_leading("#")
    |> one_line()
  end

  # Clipped before it is cleaned: a tool's output can be one huge line.
  defp one_line(text) do
    text =
      text |> String.slice(0, 2 * @max_line) |> String.replace(~r/\s+/u, " ") |> String.trim()

    if String.length(text) > @max_line,
      do: String.slice(text, 0, @max_line - 1) <> "…",
      else: text
  end

  defp text_and_images(content) when is_list(content),
    do:
      {String.trim(Translate.text(content)),
       Enum.count(content, &match?(%{"type" => "image"}, &1))}

  defp text_and_images(content), do: {String.trim(Translate.text(content)), 0}

  # The first lines of a tool's output and how many more there are.
  defp result(m) do
    {text, images} = text_and_images(m["content"])
    {lines, more} = first_lines(text, @result_lines, [])
    lines = if images > 0, do: lines ++ [plural(images, "image")], else: lines
    %{lines: lines, more: more, error: m["isError"] == true}
  end

  defp first_lines("", _k, acc), do: {Enum.reverse(acc), 0}

  defp first_lines(rest, 0, acc),
    do: {Enum.reverse(acc), length(:binary.matches(rest, "\n")) + 1}

  defp first_lines(text, k, acc) do
    {line, rest} =
      case :binary.split(text, "\n") do
        [line, rest] -> {line, rest}
        [line] -> {line, ""}
      end

    case String.trim(line) do
      "" -> first_lines(rest, k, acc)
      _ -> first_lines(rest, k - 1, [one_line(line) | acc])
    end
  end

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  # omp stamps an assistant message when it starts (`message.timestamp`, ms)
  # and its entry when it ends (`timestamp`, ISO 8601). That span is the
  # thinking's only when thinking is all the message says: one thinking part
  # and no text (tool calls may follow).
  defp thinking_duration(e, m, parts) do
    thoughts = Enum.count(parts, &match?(%{"type" => "thinking"}, &1))
    texts = Enum.count(parts, &match?(%{"type" => "text", "text" => t} when t != "", &1))

    with 1 <- thoughts,
         0 <- texts,
         start when is_integer(start) and start > 0 <- m["timestamp"],
         stamp when is_binary(stamp) <- e["timestamp"],
         {:ok, ended, _} <- DateTime.from_iso8601(stamp),
         ms when ms >= 0 and ms < 86_400_000 <- DateTime.to_unix(ended, :millisecond) - start do
      ms
    else
      _ -> nil
    end
  end
end
