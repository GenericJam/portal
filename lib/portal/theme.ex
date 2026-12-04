defmodule Portal.Theme do
  @moduledoc """
  Portal's look, from the design handoff (`design/portal-handoff/tokens/portal.json`):
  dark, JetBrains Mono, no corner radius, 1px rules.

  Colour roles: `accent` (cyan) is the prompt, connected and the primary
  action; `needs_you` (amber) is a stop, a host question or the
  can-run-commands warning; `muted` is metadata and never dimmer on `bg`
  (it keeps 4.5:1). Neither colour is used alone: each comes with a label
  or a shape (`Portal.UI.square/2`).

  `apply/0` installs it as the `Mob.Theme` (`Portal.App` at start), so the
  mob tokens (`:background`, `:primary`, `:muted`, ...) resolve to these
  colours too. Colours mob has no token for are raw ARGB from `color/1`.
  """

  @colors %{
    bg: 0xFF121417,
    panel: 0xFF1A1D22,
    line: 0xFF2A2E35,
    line_strong: 0xFF3A3F48,
    text: 0xFFDFE2E8,
    text_soft: 0xFFC3C7CF,
    muted: 0xFF9AA0AB,
    accent: 0xFF7CC4D6,
    needs_you: 0xFFE3B25C,
    on_accent: 0xFF121417,
    light_fill: 0xFFDFE2E8
  }

  # Text sizes (pt / sp) by role.
  @sizes %{meta: 12, detail: 13, base: 14, emphasis: 16, title: 18, screen_title: 28}

  @type color ::
          :bg
          | :panel
          | :line
          | :line_strong
          | :text
          | :text_soft
          | :muted
          | :accent
          | :needs_you
          | :on_accent
          | :light_fill
  @type size :: :meta | :detail | :base | :emphasis | :title | :screen_title

  @doc "A colour by role, as `0xAARRGGBB`."
  @spec color(color()) :: non_neg_integer()
  def color(name), do: Map.fetch!(@colors, name)

  @doc "A text size by role."
  @spec size(size()) :: number()
  def size(name), do: Map.fetch!(@sizes, name)

  @doc "Installs Portal's theme as the `Mob.Theme`."
  @spec apply() :: :ok
  def apply do
    Mob.Theme.set(theme())
    :ok
  end

  @doc "The `Mob.Theme` overrides: colours, no radius, the fonts."
  @spec theme() :: keyword()
  def theme do
    [
      primary: @colors.accent,
      on_primary: @colors.on_accent,
      secondary: @colors.panel,
      on_secondary: @colors.text,
      surface: @colors.panel,
      surface_raised: @colors.panel,
      on_surface: @colors.text,
      muted: @colors.muted,
      background: @colors.bg,
      on_background: @colors.text,
      error: @colors.needs_you,
      on_error: @colors.on_accent,
      border: @colors.line,
      radius_sm: 0,
      radius_md: 0,
      radius_lg: 0,
      radius_pill: 0,
      fonts: %{
        default: font("JetBrainsMono-Light"),
        regular: font("JetBrainsMono-Regular"),
        medium: font("JetBrainsMono-Medium"),
        italic: font("JetBrainsMono-LightItalic")
      }
    ]
  end

  defp font(name), do: Mob.Theme.font(name, from_file: "priv/fonts/#{name}.ttf")
end
