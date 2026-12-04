defmodule Portal.ScreenParts do
  @moduledoc """
  Pieces the machine and session screens share: list items with a trailing
  button, bordered cards, key/value rows, text fields, the big footer
  buttons, and where a scanned or pasted link leads.
  """

  alias Portal.Theme
  alias Portal.UI

  @doc """
  A list item with a 1px rule under it: `children` in a tappable column
  (`tag`, `nil`: not tappable) and an optional `trailing` node at the right
  (a `[forget]` button), outside the tappable part.
  """
  @spec item(term(), [map()], map() | nil) :: map()
  def item(tag, children, trailing \\ nil) do
    main =
      %{
        type: :box,
        props: put(%{weight: 1, fill_width: true}, :on_tap, tag && {self(), tag}),
        children: [
          %{
            type: :column,
            props: %{fill_width: true, padding_top: 14, padding_bottom: 14, gap: 2},
            children: Enum.reject(children, &is_nil/1)
          }
        ]
      }

    %{
      type: :column,
      props: %{fill_width: true},
      children: [
        %{
          type: :row,
          props: %{fill_width: true, align: :center, gap: 8},
          children: Enum.reject([main, trailing], &is_nil/1)
        },
        UI.rule()
      ]
    }
  end

  @doc "The small `[forget]` button at the end of an item, 48 tall."
  @spec forget_button(term()) :: map()
  def forget_button(tag) do
    %{
      type: :box,
      props: %{
        on_tap: {self(), tag},
        accessibility_role: "button",
        padding_left: 8,
        fill_width: false
      },
      children: [
        %{
          type: :row,
          props: %{height: 48, align: :center},
          children: [UI.text("[forget]", size: :meta, color: :muted, weight: :regular)]
        }
      ]
    }
  end

  @doc "A box with a 1px border (`:line_strong` by default) and 16 of padding."
  @spec card([map()], Theme.color()) :: map()
  def card(children, border \\ :line_strong) do
    %{
      type: :box,
      props: %{
        fill_width: true,
        border_color: Theme.color(border),
        border_width: 1,
        padding: 16
      },
      children: [%{type: :column, props: %{fill_width: true, gap: 4}, children: children}]
    }
  end

  @doc "A key/value row, 52 tall, rule under it: muted `key`, `value` (a node) right."
  @spec kv(String.t(), map()) :: map()
  def kv(key, value) do
    %{
      type: :column,
      props: %{fill_width: true},
      children: [
        %{
          type: :row,
          props: %{fill_width: true, height: 52, align: :center, gap: 8},
          children: [UI.text(key, color: :muted), UI.push(), value]
        },
        UI.rule()
      ]
    }
  end

  @doc """
  A text field in Portal's look: `value`, changes as `{:change, tag, value}`,
  return as `{:submit, tag}`. Options: `:placeholder`, `:lines` (above 1:
  multi-line).
  """
  @spec field(String.t(), atom(), keyword()) :: map()
  def field(value, tag, opts \\ []) do
    props =
      %{
        value: value,
        placeholder: Keyword.get(opts, :placeholder, ""),
        fill_width: true,
        on_change: {self(), tag},
        on_submit: {self(), tag},
        background: Theme.color(:bg),
        text_color: Theme.color(:text),
        placeholder_color: Theme.color(:muted),
        border_color: Theme.color(:line_strong),
        border_width: 1,
        corner_radius: 0,
        padding: 12,
        text_size: Theme.size(:base),
        font: :default
      }
      |> put(:lines, opts[:lines])

    %{type: :text_field, props: props, children: []}
  end

  @doc "A footer button, 56 tall (`[pair]`, `[join]`, `[cancel]`)."
  @spec big_button(String.t(), term(), atom()) :: map()
  def big_button(label, tag, kind), do: UI.button(label, tag, kind, height: 56)

  @doc "A `[back]`-style top bar: `left` button tag and label, `title` right."
  @spec bar(String.t(), term(), map() | String.t() | nil) :: map()
  def bar(label, tag, title) do
    right = if is_binary(title), do: UI.text(title, weight: :regular), else: title
    UI.top_bar(UI.button(label, tag, :plain, fill: false), right)
  end

  @doc "A machine's name with its status square: filled when online."
  @spec machine_label(String.t(), boolean(), Theme.size()) :: map()
  def machine_label(name, online?, size \\ :base) do
    UI.hstack(
      [
        UI.square(online?, if(online?, do: :accent, else: :muted)),
        UI.text(name, size: size, weight: :regular, color: if(online?, do: :text, else: :muted))
      ],
      fill: false
    )
  end

  @doc "`/Users/<name>/x` and `/home/<name>/x` as `~/x`."
  @spec short_path(String.t() | nil) :: String.t()
  def short_path(nil), do: ""
  def short_path(path), do: Regex.replace(~r{\A/(Users|home)/[^/]+(?=/|\z)}, path, "~")

  @doc "How long ago `ms` (a system time in ms) was, in words."
  @spec ago(integer(), integer()) :: String.t()
  def ago(ms, now \\ System.os_time(:millisecond)) do
    s = max(div(now - ms, 1000), 0)

    cond do
      s < 60 -> "just now"
      s < 3600 -> "#{div(s, 60)} min ago"
      s < 86_400 -> "#{div(s, 3600)}h ago"
      s < 2 * 86_400 -> "yesterday"
      true -> "#{div(s, 86_400)} days ago"
    end
  end

  @doc "`n thing` or `n things`."
  @spec count(non_neg_integer(), String.t()) :: String.t()
  def count(1, word), do: "1 #{word}"
  def count(n, word), do: "#{n} #{word}s"

  @doc """
  Where scanned, pasted or opened text leads: a pairing code to
  `Portal.PairScreen` at its check words, a Collab link to
  `Portal.JoinScreen`. Nothing connects before the user confirms there.
  """
  @spec follow(Mob.Socket.t(), String.t()) :: {:ok, Mob.Socket.t()} | {:error, String.t()}
  def follow(socket, text) do
    case Portal.Links.handle(String.trim(text)) do
      {:mac, pairing} ->
        {:ok, Mob.Socket.push_screen(socket, Portal.PairScreen, %{pairing: pairing})}

      {:collab, link} ->
        {:ok, Mob.Socket.push_screen(socket, Portal.JoinScreen, %{link: link})}

      {:error, sentence} ->
        {:error, sentence}
    end
  end

  @doc "Opens a joined session (`Portal.LiveScreen`)."
  @spec live(Mob.Socket.t(), pid(), String.t() | nil) :: Mob.Socket.t()
  def live(socket, session, machine),
    do: Mob.Socket.push_screen(socket, Portal.LiveScreen, %{session: session, machine: machine})

  @doc """
  Back to a fresh machines list that then opens the machine `room`
  (`nil`: none) and, on it, the joined `session` (`nil`: none). Used once
  a pairing or a join is done, so back from there leads to the list, not to
  the finished pairing or join.
  """
  @spec home(Mob.Socket.t(), map()) :: Mob.Socket.t()
  def home(socket, route), do: Mob.Socket.reset_to(socket, Portal.MachinesScreen, route)

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)
end
