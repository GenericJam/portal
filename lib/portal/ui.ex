defmodule Portal.UI do
  @moduledoc """
  Portal's building blocks, in the handoff's terms (`design/portal-handoff/specs/portal-screens.md`):
  bracketed text buttons at least 48 tall, 12-point muted section labels,
  1px rules, 8×8 status squares, 16 of page padding, no corner radius.
  Every function returns a mob node map; screens compose them inside
  `~MOB` with `{...}`.

  Taps go to the calling process (the screen) as `{:tap, tag}`, so call
  these from `render/1`.
  """

  alias Portal.Theme

  @page_padding 16
  @touch_min 48

  @typedoc "A mob render node."
  @type node_map :: map()

  @doc "The page padding, 16."
  @spec page_padding() :: non_neg_integer()
  def page_padding, do: @page_padding

  @doc """
  Text in Portal's type. Options: `:size` (a `Portal.Theme.size/1` role or
  a number, default `:base`), `:color` (a `Portal.Theme.color/1` role,
  default `:text`), `:weight` (`:light` (default), `:regular`, `:medium`),
  `:italic`, `:max_lines`, `:align`, plus any mob `:text` prop
  (`:padding_left`, `:weight` as `:flex`).
  """
  @spec text(String.t(), keyword()) :: node_map()
  def text(text, opts \\ []) do
    size = Keyword.get(opts, :size, :base)

    props =
      %{
        text: text,
        text_size: if(is_atom(size), do: Theme.size(size), else: size),
        text_color: Theme.color(Keyword.get(opts, :color, :text)),
        font: font(Keyword.get(opts, :weight, :light), Keyword.get(opts, :italic, false))
      }
      |> put_opt(:max_lines, opts[:max_lines])
      |> put_opt(:text_align, opts[:align] && to_string(opts[:align]))
      |> put_opt(:weight, opts[:flex])
      |> Map.merge(
        Map.new(
          Keyword.take(opts, [
            :padding,
            :padding_left,
            :padding_right,
            :padding_top,
            :padding_bottom
          ])
        )
      )

    %{type: :text, props: props, children: []}
  end

  defp font(_weight, true), do: :italic
  defp font(:regular, false), do: :regular
  defp font(:medium, false), do: :medium
  defp font(_light, false), do: :default

  @doc """
  A bracketed button, `[label]`, at least 48 tall. `kind`:

    * `:plain`: text colour, no box (the default);
    * `:accent`: cyan text, no box (a top bar's action);
    * `:primary`: cyan fill, dark text (the screen's main action);
    * `:outline`: cyan 1px outline and text;
    * `:needs_you`: amber 1px outline and text (stop);
    * `:light`: light fill, dark text (send);
    * `:amber_fill`: amber fill, dark text (answer a host question);
    * `:secondary`: text colour, strong grey 1px outline (cancel, not now).

  Options: `:fill` (span the width and centre the label, default true;
  `false` hugs the label, as a top bar's button does), `:flex` (a weight in
  a row), `:height`.
  """
  @spec button(String.t(), term(), atom(), keyword()) :: node_map()
  def button(label, tag, kind \\ :plain, opts \\ []) do
    {bg, fg, border} = button_colors(kind)
    fill? = Keyword.get(opts, :fill, true)
    # A filling or flexing button centres its label between flexible space. A
    # button that hugs its label has none: the space would take the whole row.
    centred? = fill? or opts[:flex] != nil
    label = text("[#{label}]", color: fg, weight: :regular)
    flex = %{type: :spacer, props: %{}, children: []}

    box =
      %{
        on_tap: {self(), tag},
        accessibility_role: "button",
        fill_width: fill?,
        padding_left: 12,
        padding_right: 12
      }
      |> put_opt(:background, bg && Theme.color(bg))
      |> put_opt(:border_color, border && Theme.color(border))
      |> put_opt(:border_width, border && 1)
      |> put_opt(:weight, opts[:flex])

    %{
      type: :box,
      props: box,
      children: [
        %{
          type: :row,
          props: %{
            height: Keyword.get(opts, :height, @touch_min),
            align: :center,
            fill_width: centred?
          },
          children: if(centred?, do: [flex, label, flex], else: [label])
        }
      ]
    }
  end

  defp button_colors(:plain), do: {nil, :text, nil}
  defp button_colors(:accent), do: {nil, :accent, nil}
  defp button_colors(:primary), do: {:accent, :on_accent, nil}
  defp button_colors(:outline), do: {nil, :accent, :accent}
  defp button_colors(:needs_you), do: {nil, :needs_you, :needs_you}
  defp button_colors(:light), do: {:light_fill, :on_accent, nil}
  defp button_colors(:amber_fill), do: {:needs_you, :on_accent, nil}
  defp button_colors(:secondary), do: {nil, :text, :line_strong}

  @doc """
  The top bar, 64 tall: `left` and `right` nodes (or `nil`) with a 1px rule
  under it.
  """
  @spec top_bar(node_map() | nil, node_map() | nil) :: node_map()
  def top_bar(left, right) do
    %{
      type: :column,
      props: %{fill_width: true},
      children: [
        %{
          type: :row,
          props: %{
            fill_width: true,
            height: 64,
            align: :center,
            padding_left: @page_padding,
            padding_right: @page_padding
          },
          children:
            Enum.reject(
              [left, %{type: :spacer, props: %{}, children: []}, right],
              &is_nil/1
            )
        },
        rule()
      ]
    }
  end

  @doc ~s{A 12-point muted section label ("Your machines", "Running").}
  @spec section_label(String.t()) :: node_map()
  def section_label(label),
    do:
      text(label, size: :meta, color: :muted, weight: :medium, padding_top: 28, padding_bottom: 8)

  @doc "A 1px rule, `:line` (or `:line_strong`)."
  @spec rule(Theme.color()) :: node_map()
  def rule(color \\ :line),
    do: %{type: :divider, props: %{color: Theme.color(color), thickness: 1}, children: []}

  @doc """
  The 8×8 status square: filled is online / live, hollow is idle, a running
  step or offline. `color` defaults to `:accent`.
  """
  @spec square(boolean(), Theme.color()) :: node_map()
  def square(filled?, color \\ :accent) do
    c = Theme.color(color)
    props = %{width: 8, height: 8, fill_width: false, border_color: c, border_width: 1}
    props = if filled?, do: Map.put(props, :background, c), else: props
    %{type: :box, props: props, children: [%{type: :spacer, props: %{size: 6}, children: []}]}
  end

  @doc """
  A list row with a 1px rule under it: `children` in a column, 12 above and
  below, with the page padding. `tag` makes the whole row tappable (`nil`:
  not tappable).
  """
  @spec row(term(), [node_map()]) :: node_map()
  def row(tag, children) do
    box =
      %{fill_width: true, padding_left: @page_padding, padding_right: @page_padding}
      |> put_opt(:on_tap, tag && {self(), tag})

    %{
      type: :column,
      props: %{fill_width: true},
      children: [
        %{
          type: :box,
          props: box,
          children: [
            %{
              type: :column,
              props: %{
                fill_width: true,
                padding_top: 12,
                padding_bottom: 12,
                gap: 4
              },
              children: children
            }
          ]
        },
        rule()
      ]
    }
  end

  @doc "A row of nodes, vertically centred, `gap` apart (8)."
  @spec hstack([node_map() | nil], keyword()) :: node_map()
  def hstack(children, opts \\ []) do
    %{
      type: :row,
      props: %{
        fill_width: Keyword.get(opts, :fill, true),
        align: :center,
        gap: Keyword.get(opts, :gap, 8)
      },
      children: Enum.reject(children, &is_nil/1)
    }
  end

  @doc "A flexible spacer: in a row, pushes what follows to the end."
  @spec push() :: node_map()
  def push, do: %{type: :spacer, props: %{}, children: []}

  @doc "A fixed gap of `size`."
  @spec gap(number()) :: node_map()
  def gap(size), do: %{type: :spacer, props: %{size: size}, children: []}

  @doc """
  A screen: the background, then `header` (a `top_bar/2`, not scrolling),
  then `body` nodes in a scrolling column with the page padding, then
  `footer` nodes (not scrolling).
  """
  @spec screen(node_map() | nil, [node_map()], [node_map()]) :: node_map()
  def screen(header, body, footer \\ []) do
    scroll = %{
      type: :scroll,
      props: %{weight: 1, background: Theme.color(:bg)},
      children: [
        %{
          type: :column,
          props: %{
            fill_width: true,
            padding_left: @page_padding,
            padding_right: @page_padding,
            padding_bottom: 24
          },
          children: body
        }
      ]
    }

    foot =
      if footer == [],
        do: [],
        else: [
          %{
            type: :column,
            props: %{
              fill_width: true,
              padding: @page_padding,
              gap: 8,
              background: Theme.color(:bg)
            },
            children: footer
          }
        ]

    %{
      type: :column,
      props: %{fill_width: true, fill_height: true, background: Theme.color(:bg)},
      children: Enum.reject([header], &is_nil/1) ++ [scroll | foot]
    }
  end

  defp put_opt(map, _key, nil), do: map
  defp put_opt(map, _key, false), do: map
  defp put_opt(map, key, value), do: Map.put(map, key, value)
end
