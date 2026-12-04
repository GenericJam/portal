defmodule Portal.Collab.Translate do
  @moduledoc """
  omp's Collab frames in Portal's terms: the session entries the session
  screen shows and the events `Portal.Collab.Session` sends.

  Everything from the host is untrusted input (anyone holding the room key
  can play host), so this module is also the boundary that checks shapes:
  only the fields Portal uses, of the types it expects, survive; strings
  are bounded; counts are clamped.

  Entries keep omp's format, with a few exceptions the screen would
  otherwise drop or show wrongly:

    * a prompt from a Collab guest (`custom_message` `collab-prompt`) is a
      user message;
    * a `custom_message` with `display: false` is hidden, as in omp; any other
      is an aside, whatever its `customType`, so the host can't draw rows
      that look like Portal's own notices;
    * a `branch_summary` is an aside;
    * `developer` messages and `thinking_level_change` are hidden.

  Unknown entry types are hidden too; omp's wire package asks clients to
  tolerate them.
  """

  @max_label 200
  @max_reason 300
  @max_options 50
  @max_queue 99

  @doc "The entry to render for an omp entry, or `nil` to show nothing."
  @spec entry(term()) :: map() | nil
  def entry(%{"type" => "message", "message" => %{"role" => role} = m} = e)
      when role in ["user", "assistant", "toolResult"],
      do: e |> base() |> Map.merge(%{"type" => "message", "message" => message(role, m)})

  def entry(%{"type" => "custom_message", "customType" => "collab-prompt"} = e) do
    message = %{"role" => "user", "content" => content(e["content"])}
    e |> base() |> Map.merge(%{"type" => "message", "message" => message})
  end

  def entry(%{"type" => "custom_message", "display" => false}), do: nil

  def entry(%{"type" => "custom_message"} = e),
    do: aside(e, text(content(e["content"])))

  def entry(%{"type" => "branch_summary", "summary" => summary} = e) when is_binary(summary),
    do: aside(e, "branch summary: " <> summary)

  def entry(%{"type" => "compaction"} = e) do
    e
    |> base()
    |> Map.merge(%{"type" => "compaction"})
    |> put_if(e["summary"], &is_binary/1, "summary")
    |> put_if(e["tokensBefore"], &is_integer/1, "tokensBefore")
  end

  def entry(%{"type" => "model_change", "model" => model} = e) when is_binary(model),
    do: e |> base() |> Map.merge(%{"type" => "model_change", "model" => clip(model, @max_label)})

  def entry(_entry), do: nil

  defp base(e) do
    %{}
    |> put_if(e["id"], &is_binary/1, "id")
    |> put_if(e["parentId"], &is_binary/1, "parentId")
    |> put_if(e["timestamp"], &is_binary/1, "timestamp")
  end

  defp aside(e, text) do
    e
    |> base()
    |> Map.merge(%{"type" => "custom_message", "customType" => "remote.aside", "content" => text})
  end

  defp message(role, m) do
    %{"role" => role, "content" => content(m["content"])}
    |> put_if(m["timestamp"], &is_integer/1, "timestamp")
    |> put_if(m["errorMessage"], &is_binary/1, "errorMessage")
    |> put_if(m["model"], &is_binary/1, "model")
    |> put_if(m["stopReason"], &is_binary/1, "stopReason")
    |> put_if(m["toolCallId"], &is_binary/1, "toolCallId")
    |> put_if(m["toolName"], &is_binary/1, "toolName")
    |> put_if(m["isError"], &is_boolean/1, "isError")
    |> put_if(usage(m["usage"]), &is_map/1, "usage")
  end

  # Text, thinking, tool calls and images with the field types Term reads;
  # anything else is dropped.
  defp content(text) when is_binary(text), do: text
  defp content(parts) when is_list(parts), do: Enum.flat_map(parts, &part/1)
  defp content(_), do: ""

  defp part(%{"type" => "text", "text" => t}) when is_binary(t),
    do: [%{"type" => "text", "text" => t}]

  defp part(%{"type" => "thinking", "thinking" => t}) when is_binary(t),
    do: [%{"type" => "thinking", "thinking" => t}]

  defp part(%{"type" => "toolCall", "name" => name} = c) when is_binary(name) do
    args = if is_map(c["arguments"]), do: c["arguments"], else: %{}
    id = if is_binary(c["id"]), do: c["id"], else: ""
    [%{"type" => "toolCall", "id" => id, "name" => clip(name, @max_label), "arguments" => args}]
  end

  defp part(%{"type" => "image", "data" => d, "mimeType" => m})
       when is_binary(d) and is_binary(m),
       do: [%{"type" => "image", "data" => d, "mimeType" => m}]

  defp part(_), do: []

  defp usage(%{} = u) do
    cost = with %{"total" => t} when is_number(t) <- u["cost"], do: t

    if is_number(cost) and is_integer(u["totalTokens"]) do
      %{
        "totalTokens" => u["totalTokens"],
        "output" => int(u["output"]),
        "input" => int(u["input"]),
        "cost" => %{"total" => cost}
      }
    end
  end

  defp usage(_), do: nil

  defp int(n) when is_integer(n), do: n
  defp int(_), do: 0

  defp put_if(map, value, ok?, key), do: if(ok?.(value), do: Map.put(map, key, value), else: map)

  @doc "A host-sent label (session name, directory): a bounded string, or `nil`."
  @spec label(term()) :: String.t() | nil
  def label(text) when is_binary(text) and text != "", do: clip(text, @max_label)
  def label(_), do: nil

  @doc "A host-sent reason (`bye`, `error`): a bounded string."
  @spec reason(term()) :: String.t()
  def reason(text) when is_binary(text) and text != "", do: clip(text, @max_reason)
  def reason(_), do: "no reason given"

  @doc "The host's queued-message count, clamped to 0..#{@max_queue}."
  @spec queued(term()) :: non_neg_integer()
  def queued(n) when is_integer(n), do: n |> max(0) |> min(@max_queue)
  def queued(_), do: 0

  @doc """
  A host question (`ui-request`) Portal can show: a select, or an editor;
  `nil` for anything else. Select options become `%{"label", "value",
  "description"}`: `label` is clipped for display, `value` is the option
  exactly as the host sent it, the answer the host expects back.
  """
  @spec question(term()) :: map() | nil
  def question(%{"reqId" => id, "kind" => "select", "options" => options} = q)
      when is_integer(id) and is_list(options) do
    options =
      options
      |> Enum.flat_map(fn
        value when is_binary(value) and value != "" ->
          [%{"label" => clip(value, @max_label), "value" => value, "description" => ""}]

        %{"label" => value} = o when is_binary(value) and value != "" ->
          [
            %{
              "label" => clip(value, @max_label),
              "value" => value,
              "description" => label(o["description"]) || ""
            }
          ]

        _ ->
          []
      end)
      |> Enum.take(@max_options)

    if options == [],
      do: nil,
      else: %{
        "reqId" => id,
        "kind" => "select",
        "title" => label(q["title"]) || "",
        "options" => options
      }
  end

  def question(%{"reqId" => id, "kind" => "editor"} = q) when is_integer(id),
    do: %{"reqId" => id, "kind" => "editor", "title" => label(q["title"]) || ""}

  def question(_), do: nil

  defp clip(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  @doc """
  A notice row from the remote side (`level`: `"info"`, `"warning"` or
  `"error"`), stamped now. It lives only on this phone.
  """
  @spec notice(String.t(), String.t()) :: map()
  def notice(level, text) do
    %{
      "type" => "custom_message",
      "customType" => if(level == "error", do: "remote.error", else: "remote.notice"),
      "content" => text,
      "display" => true,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  @doc ~s|A model as Portal shows it: `"provider/id"`, or `"remote"`.|
  @spec model(term()) :: String.t()
  def model(%{"provider" => p, "id" => id}) when is_binary(p) and is_binary(id),
    do: clip("#{p}/#{id}", @max_label)

  def model(%{"id" => id}) when is_binary(id), do: clip(id, @max_label)
  def model(_), do: "remote"

  @doc """
  The text of an assistant message streamed so far. omp sends the whole
  message on every `message_update`; Portal's stream takes deltas.
  """
  @spec stream_text(term()) :: String.t()
  def stream_text(%{"content" => c}), do: text(content(c))
  def stream_text(_message), do: ""

  @doc """
  The delta between the text already streamed and the text now: `{delta,
  text}`. A rewrite that doesn't extend the old text yields no delta (the
  final entry replaces the stream anyway).
  """
  @spec delta(String.t(), String.t()) :: {String.t(), String.t()}
  def delta(old, new) do
    if String.starts_with?(new, old),
      do: {binary_part(new, byte_size(old), byte_size(new) - byte_size(old)), new},
      else: {"", new}
  end

  @doc """
  The Portal event for an omp agent event (`AgentEvent` in pi-wire), as a
  list (empty when Portal shows nothing for it). `message_*` events are
  handled by the session, which tracks the stream.
  """
  @spec event(map()) :: [map()]
  def event(%{"type" => "tool_execution_start"} = e),
    do: [%{type: :tool_execution_start, id: e["toolCallId"], name: tool(e), arguments: e["args"]}]

  def event(%{"type" => "tool_execution_end"} = e),
    do: [
      %{
        type: :tool_execution_end,
        id: e["toolCallId"],
        name: tool(e),
        text: "",
        is_error: e["isError"] == true
      }
    ]

  def event(%{"type" => "auto_retry_start"} = e),
    do: [
      %{
        type: :retry,
        attempt: e["attempt"],
        delay_ms: int(e["delayMs"]),
        error: label(e["errorMessage"])
      }
    ]

  def event(%{"type" => "auto_compaction_start"} = e),
    do: [%{type: :compaction_start, reason: label(e["reason"]), tokens: nil}]

  def event(_event), do: []

  defp tool(e), do: label(e["toolName"]) || "tool"

  @doc """
  A notice for omp events Portal has no event for, or `nil`: `notice`,
  failed retries and compaction results. The text starts with `host: `, so a
  host can't word one like Portal's own notices.
  """
  @spec event_notice(map()) :: {String.t(), String.t()} | nil
  def event_notice(%{"type" => "notice", "message" => m} = e) when is_binary(m),
    do: {if(e["level"] == "error", do: "error", else: "info"), "host: " <> reason(m)}

  def event_notice(%{"type" => "auto_retry_end", "success" => false} = e),
    do: {"error", "host: " <> (label(e["finalError"]) || "retry failed")}

  def event_notice(%{"type" => "auto_compaction_end"} = e) do
    cond do
      e["skipped"] == true ->
        nil

      e["aborted"] == true ->
        {"info", "host: compaction aborted"}

      e["errorMessage"] != nil ->
        {"error", "host: compaction failed: " <> reason(e["errorMessage"])}

      true ->
        nil
    end
  end

  def event_notice(_event), do: nil

  @doc "The text parts of a message's content, joined; a string content as is."
  @spec text(term()) :: String.t()
  def text(content) when is_binary(content), do: content

  def text(content) when is_list(content),
    do: for(%{"type" => "text", "text" => t} <- content, is_binary(t), into: "", do: t)

  def text(_content), do: ""
end
