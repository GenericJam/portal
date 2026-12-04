defmodule Portal.MarkdownTest do
  use ExUnit.Case, async: true

  alias Portal.Markdown
  alias Portal.Theme

  defp texts(nodes), do: nodes |> Enum.flat_map(&flatten/1) |> Enum.map(& &1.props.text)

  defp flatten(%{type: :text} = node), do: [node]
  defp flatten(%{children: children}), do: Enum.flat_map(children, &flatten/1)

  test "headings lose their #s and are medium, with a gap above" do
    assert Markdown.parse("### Next steps ###") == [{:heading, 3, "Next steps"}]

    [node] = Markdown.nodes(Markdown.parse("## Plan"))
    assert %{text: "Plan", font: :medium, padding_top: 8} = node.props
  end

  test "a paragraph joins its lines, a hard break stays a line break" do
    assert Markdown.parse("one\ntwo  \nthree\\\nfour\n\nnext") == [
             {:paragraph, "one two\nthree\nfour"},
             {:paragraph, "next"}
           ]
  end

  test "inline markers go, words, code and link text stay" do
    assert Markdown.inline("**bold**, __strong__, *em*, _em_ and ***both***") ==
             "bold, strong, em, em and both"

    assert Markdown.inline("snake_case_name and a_b_c stay, 2 * 3 * 4 too") ==
             "snake_case_name and a_b_c stay, 2 * 3 * 4 too"

    assert Markdown.inline("run `mix *test*` or ``a ` b``") == "run mix *test* or a ` b"

    assert Markdown.inline("see [the docs](https://x.dev/a_b \"t\") and <https://y.dev>") ==
             "see the docs and https://y.dev"

    assert Markdown.inline("![chart](c.png) ![](d.png)") == "chart d.png"
    assert Markdown.inline("~~old~~ new, \\*not em\\*") == "old new, *not em*"
  end

  test "lists keep their bullets and numbers, nest by indent and take continuations" do
    text = """
    - one
      more of one
    - two
        - two a
            - deeper
    * three

    1. first
    2) second
    """

    assert Markdown.parse(text) == [
             {:item, 0, "•", "one more of one"},
             {:item, 0, "•", "two"},
             {:item, 1, "•", "two a"},
             {:item, 2, "•", "deeper"},
             {:item, 0, "•", "three"},
             {:item, 0, "1.", "first"},
             {:item, 0, "2)", "second"}
           ]

    [_, _, nested | _] = Markdown.nodes(Markdown.parse(text))

    assert %{type: :row, props: %{padding_left: 16, align: :top}, children: [marker, body]} =
             nested

    # The marker lines up with the text's first line.
    assert %{text: "•", line_height: lh} = marker.props
    assert lh == body.props.line_height
    # The text takes the rest of the row, so its wrapped lines stay indented.
    assert body.props.weight == 1
  end

  test "a fenced code block keeps its lines as they are and scrolls sideways" do
    text = "```elixir\n  def x, do: **1**\n\n```\nafter"

    assert Markdown.parse(text) == [{:code, ["  def x, do: **1**"]}, {:paragraph, "after"}]

    [code, _] = Markdown.nodes(Markdown.parse(text))
    assert %{type: :scroll, props: %{axis: "horizontal", background: bg}} = code
    assert bg == Theme.color(:panel)
    assert [%{props: %{font: :regular}}] = Enum.flat_map(code.children, &flatten/1)

    # A fence inside a list item, indented with it.
    assert Markdown.parse("- run:\n   ```\n   mix test\n   ```") == [
             {:item, 0, "•", "run:"},
             {:code, ["mix test"]}
           ]
  end

  test "pipe tables lose the separator and line up their columns" do
    text = """
    | Name | Count | Note |
    |:-----|------:|:----:|
    | a \\| b | 1 | x |
    | **long** name | 22 |
    """

    assert [{:table, [:left, :right, :center], ["Name", "Count", "Note"], rows}] =
             Markdown.parse(text)

    assert rows == [["a | b", "1", "x"], ["long name", "22"]]

    [table] = Markdown.nodes(Markdown.parse(text))
    assert %{type: :scroll, props: %{axis: "horizontal"}} = table

    assert texts([table]) == [
             "Name      │ Count │ Note",
             "──────────┼───────┼─────",
             "a | b     │     1 │  x  ",
             "long name │    22 │     "
           ]

    assert [%{props: %{font: :medium}} | _] = Enum.flat_map(table.children, &flatten/1)
  end

  test "a table may follow a paragraph line, and needs no outer pipes" do
    assert Markdown.parse("Totals:\na | b\n--|--\n1 | 2") == [
             {:paragraph, "Totals:"},
             {:table, [:left, :left], ["a", "b"], [["1", "2"]]}
           ]
  end

  test "quotes are muted with a bar, rules are rules" do
    assert Markdown.parse("> said _this_\n> and that\n>\n> again\n\n***") == [
             {:quote, "said this and that\nagain"},
             :rule
           ]

    [quote, rule] = Markdown.nodes(Markdown.parse("> said\n\n---"))
    assert texts([quote]) == ["│", "said"]

    assert Enum.all?(
             Enum.flat_map([quote], &flatten/1),
             &(&1.props.text_color == Theme.color(:muted))
           )

    assert rule.type == :divider
  end

  test "dimmed, everything is muted" do
    nodes =
      Markdown.nodes(Markdown.parse("# H\n\ntext\n\n- item\n\n| a |\n|---|\n| 1 |"), dim: true)

    colors = nodes |> Enum.flat_map(&flatten/1) |> Enum.map(& &1.props.text_color) |> Enum.uniq()
    assert colors == [Theme.color(:muted)]
  end

  test "text cut off while it streams parses into something sensible at every point" do
    full = """
    ## Result

    The **fix** works:

    ```elixir
    def parse(t), do: t
    ```

    | case | ok |
    |------|----|
    | eof  | yes |

    - done
    > note
    """

    for n <- 0..String.length(full) do
      partial = String.slice(full, 0, n)
      blocks = Markdown.parse(partial)
      assert is_list(Markdown.nodes(blocks))
    end

    # An open fence holds the rest. A header and a half separator are a table.
    assert Markdown.parse("text\n```elixir\ndef x") == [{:paragraph, "text"}, {:code, ["def x"]}]
    assert Markdown.parse("```\n") == [{:code, []}]
    assert Markdown.parse("| a | b |\n|--") == [{:table, [:left], ["a", "b"], []}]

    assert Markdown.parse("**half bold and `half code") == [
             {:paragraph, "**half bold and `half code"}
           ]

    [table] = Markdown.nodes(Markdown.parse("| a | b |\n|--"))
    assert texts([table]) == ["a │ b", "──┼──"]
  end
end
