defmodule Portal.Markdown do
  @moduledoc """
  The Markdown of an assistant reply, read the way omp's terminal shows it.
  Mob's text has no inline styles, so this works by blocks: each block is
  one or a few text nodes, and inline markup is dropped.

  `parse/1` turns text into blocks, pure and in one pass over the lines:

    * `{:heading, level, text}`.
    * `{:paragraph, text}`: lines joined with spaces (a line ending in two
      spaces or `\\` keeps its break).
    * `{:item, level, marker, text}`: a list item, `marker` `"•"` or its
      number (`"1."`), `level` from its indent.
    * `{:code, lines}`: a fenced code block, also while its fence is still
      open (a reply streaming in).
    * `{:table, aligns, header, rows}`: a pipe table, cells as text,
      `aligns` `:left`, `:right` or `:center` per column.
    * `{:quote, text}`.
    * `:rule`.

  Inline, `**bold**`, `__bold__`, `*em*`, `_em_` and `~~gone~~` lose their
  markers (an `_` inside a word, as in `snake_case`, stays), code spans
  lose their backticks and keep their text as is, a link or image shows its
  text (or its address when it has none), and backslash escapes are
  resolved.

  `nodes/2` renders blocks as mob nodes.
  """

  alias Portal.Theme
  alias Portal.UI

  @type block ::
          {:heading, 1..6, String.t()}
          | {:paragraph, String.t()}
          | {:item, non_neg_integer(), String.t(), String.t()}
          | {:code, [String.t()]}
          | {:table, [:left | :right | :center], [String.t()], [[String.t()]]}
          | {:quote, String.t()}
          | :rule

  @max_level 4

  @fence ~r/^(\s*)(`{3,}|~{3,})\s*([^`\s]*)/
  @heading ~r/^\s{0,3}(\#{1,6})(?:\s+(.*?))?(?:\s+#+)?\s*$/
  @rule ~r/^\s{0,3}([-*_])(?:\s*\1){2,}\s*$/
  @item ~r/^(\s*)([-*+]|\d{1,9}[.)])(?:\s+(.*))?$/
  @quote ~r/^\s{0,3}>/
  @separator ~r/^\s*\|?\s*:?-+:?\s*(\|\s*:?-*:?\s*)*\|?\s*$/

  # ── parsing ──

  @doc "The blocks of `text`."
  @spec parse(String.t()) :: [block()]
  def parse(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> blocks([])
  end

  defp blocks([], acc), do: Enum.reverse(acc)

  defp blocks([line | rest] = lines, acc) do
    cond do
      blank?(line) ->
        blocks(rest, acc)

      match = Regex.run(@fence, line) ->
        [_, indent, fence, _lang] = match
        {code, rest} = code(rest, fence, String.length(indent), [])
        blocks(rest, [{:code, code} | acc])

      match = Regex.run(@heading, line) ->
        blocks(rest, [heading(match) | acc])

      Regex.match?(@rule, line) ->
        blocks(rest, [:rule | acc])

      table_start?(lines) ->
        {table, rest} = table(lines)
        blocks(rest, [table | acc])

      Regex.match?(@quote, line) ->
        {quoted, rest} = Enum.split_while(lines, &Regex.match?(@quote, &1))
        blocks(rest, [{:quote, quote_text(quoted)} | acc])

      Regex.match?(@item, line) ->
        {rest, acc} = items(lines, [], acc)
        blocks(rest, acc)

      true ->
        {para, rest} = take_text(rest, [])
        blocks(rest, [{:paragraph, join([line | para])} | acc])
    end
  end

  defp blank?(line), do: String.trim(line) == ""

  # A line that starts a block of its own, ending a paragraph or an item.
  defp interrupts?([line | _] = lines) do
    Regex.match?(@fence, line) or Regex.match?(@heading, line) or Regex.match?(@rule, line) or
      Regex.match?(@quote, line) or Regex.match?(@item, line) or table_start?(lines)
  end

  defp heading([_, hashes, text]), do: {:heading, byte_size(hashes), inline(text)}
  defp heading([_, hashes]), do: {:heading, byte_size(hashes), ""}

  # The lines up to the closing fence (the same character, at least as
  # long), or to the end while the reply is still streaming.
  defp code([], _fence, _indent, acc), do: {code_lines(acc), []}

  defp code([line | rest], fence, indent, acc) do
    trimmed = String.trim(line)

    if String.starts_with?(trimmed, fence) and
         String.trim(trimmed, binary_part(fence, 0, 1)) == "" do
      {code_lines(acc), rest}
    else
      code(rest, fence, indent, [dedent(line, indent) | acc])
    end
  end

  # Without the blank lines at the end (a newline still streaming in).
  defp code_lines(rev), do: rev |> Enum.drop_while(&blank?/1) |> Enum.reverse()

  defp dedent(line, 0), do: line

  defp dedent(line, n) do
    {lead, rest} = String.split_at(line, n)
    if String.trim(lead) == "", do: rest, else: line
  end

  # ── lists ──

  # Items in a row, blank lines between them allowed. `stack` holds the
  # indents of the enclosing items, innermost first.
  defp items([], _stack, acc), do: {[], acc}

  defp items([line | rest] = lines, stack, acc) do
    cond do
      # The list goes on past blank lines only if an item follows them.
      blank?(line) ->
        items(Enum.drop_while(rest, &blank?/1), stack, acc)

      match = Regex.run(@item, line) ->
        [indent, marker, text] = item_parts(match)
        {level, stack} = level(stack, String.length(indent))
        {more, rest} = take_text(rest, [])
        item = {:item, min(level, @max_level), marker(marker), join([text | more])}
        items(rest, stack, [item | acc])

      true ->
        {lines, acc}
    end
  end

  defp item_parts([_, indent, marker, text]), do: [indent, marker, text]
  defp item_parts([_, indent, marker]), do: [indent, marker, ""]

  defp marker(m) when m in ["-", "*", "+"], do: "•"
  defp marker(m), do: m

  defp level(stack, indent) do
    stack = Enum.drop_while(stack, &(&1 > indent))

    case stack do
      [^indent | _] -> {length(stack) - 1, stack}
      _ -> {length(stack), [indent | stack]}
    end
  end

  # ── quotes ──

  defp quote_text(lines) do
    lines
    |> Enum.map(&Regex.replace(~r/^\s{0,3}(?:>\s?)+/, &1, ""))
    |> Enum.chunk_by(&blank?/1)
    |> Enum.reject(fn [l | _] -> blank?(l) end)
    |> Enum.map_join("\n", &join/1)
  end

  # ── tables ──

  defp table_start?([line, next | _]),
    do:
      String.contains?(line, "|") and String.contains?(next, "|") and
        Regex.match?(@separator, next)

  defp table_start?(_lines), do: false

  defp table([header, separator | rest]) do
    {body, rest} = Enum.split_while(rest, &(not blank?(&1) and String.contains?(&1, "|")))
    aligns = separator |> cells() |> Enum.map(&align/1)
    rows = Enum.map(body, &Enum.map(cells(&1), fn cell -> inline(cell) end))
    {{:table, aligns, Enum.map(cells(header), &inline/1), rows}, rest}
  end

  defp cells(line) do
    line
    |> String.trim()
    |> String.trim_leading("|")
    |> trim_closing_pipe()
    |> String.split(~r/(?<!\\)\|/)
    |> Enum.map(&(&1 |> String.trim() |> String.replace("\\|", "|")))
  end

  defp trim_closing_pipe(line) do
    if String.ends_with?(line, "|") and not String.ends_with?(line, "\\|"),
      do: binary_part(line, 0, byte_size(line) - 1),
      else: line
  end

  defp align(cell) do
    case {String.starts_with?(cell, ":"), String.ends_with?(cell, ":")} do
      {true, true} -> :center
      {false, true} -> :right
      _ -> :left
    end
  end

  # ── inline ──

  # Lines of a paragraph as one text: a soft break is a space, a hard one
  # (two trailing spaces or a backslash) a newline.
  defp join(lines), do: lines |> breaks([]) |> IO.iodata_to_binary() |> inline()

  defp breaks([], acc), do: Enum.reverse(acc)
  defp breaks([last], acc), do: Enum.reverse([String.trim(last) | acc])

  defp breaks([line | rest], acc) do
    line = String.trim_leading(line)

    {text, sep} =
      cond do
        String.ends_with?(line, "\\") -> {binary_part(line, 0, byte_size(line) - 1), "\n"}
        String.ends_with?(line, "  ") -> {String.trim_trailing(line), "\n"}
        true -> {String.trim_trailing(line), " "}
      end

    breaks(rest, [sep, text | acc])
  end

  # The lines of a paragraph or an item: up to a blank line or a line that
  # starts another block.
  defp take_text([], acc), do: {Enum.reverse(acc), []}

  defp take_text([line | rest] = lines, acc) do
    if blank?(line) or interrupts?(lines),
      do: {Enum.reverse(acc), lines},
      else: take_text(rest, [line | acc])
  end

  @code_span ~r/(`+)(.+?)\1/s

  @doc "Inline Markdown as plain text: markers dropped, code and links kept as their text."
  @spec inline(String.t()) :: String.t()
  def inline(text) do
    @code_span
    |> Regex.split(text, include_captures: true)
    |> Enum.with_index()
    |> Enum.map_join(fn
      {span, i} when rem(i, 2) == 1 -> code_span(span)
      {plain, _} -> plain(plain)
    end)
  end

  defp code_span(span) do
    n = byte_size(span) - byte_size(String.trim_leading(span, "`"))
    inner = binary_part(span, n, byte_size(span) - 2 * n)

    if String.starts_with?(inner, " ") and String.ends_with?(inner, " ") and
         String.trim(inner) != "",
       do: binary_part(inner, 1, byte_size(inner) - 2),
       else: inner
  end

  defp plain(text) do
    text
    |> replace(~r/!?\[([^\]]*)\]\(<?([^)\s>]*)>?(?:\s+"[^"]*")?\)/u, fn _, label, url ->
      if label == "", do: url, else: label
    end)
    |> replace(~r/<((?:https?|mailto):[^>\s]+)>/u, fn _, url -> url end)
    |> replace(~r/(?<!\\)\*\*(?=\S)(.+?)(?<=\S)\*\*/u, fn _, t -> t end)
    |> replace(~r/(?<![\w\\])__(?=\S)(.+?)(?<=\S)__(?!\w)/u, fn _, t -> t end)
    |> replace(~r/(?<!\\)~~(?=\S)(.+?)(?<=\S)~~/u, fn _, t -> t end)
    |> replace(~r/(?<![\w*\\])\*(?=[^\s*])(.+?)(?<=[^\s*\\])\*(?![\w*])/u, fn _, t -> t end)
    |> replace(~r/(?<![\w\\])_(?=[^\s_])(.+?)(?<=[^\s_\\])_(?!\w)/u, fn _, t -> t end)
    |> replace(~r/\\([\\`*_{}\[\]()#+\-.!|<>~])/u, fn _, c -> c end)
  end

  defp replace(text, regex, fun), do: Regex.replace(regex, text, fun)

  # ── rendering ──

  @doc """
  Mob nodes for `blocks`, in a reply's colours. `dim: true` mutes them all
  (the transcript while the host waits for an answer).
  """
  @spec nodes([block()], keyword()) :: [UI.node_map()]
  def nodes(blocks, opts \\ []) do
    dim = Keyword.get(opts, :dim, false)
    Enum.map(blocks, &node(&1, dim))
  end

  defp color(true, _role), do: :muted
  defp color(false, role), do: role

  defp node({:heading, _level, text}, dim),
    do: UI.text(text, color: color(dim, :text), weight: :medium, padding_top: 8)

  defp node({:paragraph, text}, dim), do: prose(text, color(dim, :text_soft))

  # The marker sits on the item's first line: top-aligned, with the text's
  # line height.
  defp node({:item, level, marker, text}, dim) do
    %{
      type: :row,
      props: %{fill_width: true, align: :top, gap: 8, padding_left: level * 16},
      children: [
        prose(marker, color(dim, :muted)),
        prose(text, color(dim, :text_soft)) |> put_prop(:weight, 1)
      ]
    }
  end

  # Muted already, so it looks the same dimmed.
  defp node({:quote, text}, _dim) do
    %{
      type: :row,
      props: %{fill_width: true, align: :top, gap: 8},
      children: [prose("│", :muted), prose(text, :muted) |> put_prop(:weight, 1)]
    }
  end

  defp node(:rule, _dim), do: UI.rule()

  defp node({:code, lines}, dim) do
    sideways([
      UI.text(Enum.join(lines, "\n"),
        size: :detail,
        weight: :regular,
        color: color(dim, :text_soft)
      )
    ])
  end

  defp node({:table, aligns, header, rows}, dim) do
    count = Enum.max([length(header) | Enum.map(rows, &length/1)])
    pad = fn cells -> cells ++ List.duplicate("", count - length(cells)) end
    header = pad.(header)
    rows = Enum.map(rows, pad)
    aligns = aligns ++ List.duplicate(:left, max(count - length(aligns), 0))

    widths =
      Enum.reduce([header | rows], List.duplicate(1, count), fn row, widths ->
        Enum.zip_with(row, widths, &max(String.length(&1), &2))
      end)

    line = fn row -> [row, widths, aligns] |> Enum.zip_with(&cell/1) |> Enum.join(" │ ") end
    rule = Enum.map_join(widths, "─┼─", &String.duplicate("─", &1))

    sideways(
      [
        UI.text(line.(header), size: :detail, weight: :medium, color: color(dim, :text)),
        UI.text(rule, size: :detail, color: :muted)
      ] ++
        Enum.map(rows, &UI.text(line.(&1), size: :detail, color: color(dim, :text_soft)))
    )
  end

  defp cell([text, width, :right]), do: String.pad_leading(text, width)

  defp cell([text, width, :center]) do
    left = div(width - String.length(text), 2)
    text |> String.pad_leading(String.length(text) + left) |> String.pad_trailing(width)
  end

  defp cell([text, width, _left]), do: String.pad_trailing(text, width)

  defp prose(text, color), do: UI.text(text, color: color) |> put_prop(:line_height, 1.6)

  # Lines that keep their shape: a panel that scrolls sideways, no wrapping.
  defp sideways(lines) do
    %{
      type: :scroll,
      props: %{axis: "horizontal", fill_width: true, background: Theme.color(:panel)},
      children: [%{type: :column, props: %{padding: 12, gap: 2}, children: lines}]
    }
  end

  defp put_prop(node, key, value), do: %{node | props: Map.put(node.props, key, value)}
end
