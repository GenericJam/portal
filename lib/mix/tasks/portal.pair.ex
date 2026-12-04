defmodule Mix.Tasks.Portal.Pair do
  @shortdoc "Pairs the phone with this Mac once, to list its shared omp sessions"
  @moduledoc """
  Shows the QR that pairs Portal on the phone with this Mac:

      mix portal.pair                 # the Mac's pairing code
      mix portal.pair --name "Studio" # the name the phone shows
      mix portal.pair --new           # a new code: phones paired before must pair again
      mix portal.pair --relay wss://relay.example
      mix portal.pair --fallback wss://other.example   # repeatable, at most 3
      mix portal.pair --no-fallback   # no fallback relay
      mix portal.pair --text          # also print the code as text

  Once paired, the phone lists every shared omp session on this Mac and
  joins one with a tap, while `mix portal.host` runs (`--install` runs it
  at login). The code is made once and kept in
  `~/.config/portal/mac_host.json` (`Mix.Portal.Host`): showing it again
  shows the same code. A running `mix portal.host` moves to a new code
  within seconds.

  The relay is `wss://my.omp.sh` (omp's) unless `--relay` or
  `$PORTAL_RELAY` names another, and stays the one the code was made with.
  Another relay means a new room: phones paired before must pair again.
  Fallback relays (`--fallback`, else `$PORTAL_RELAY_FALLBACK`,
  comma-separated) hold the same room: the host keeps it open on each, and
  the phone moves to one while the main relay doesn't work. There are none
  unless you name them. Phones paired before keep working on the main
  relay, and learn the fallbacks when they pair again.

  The code is a secret: whoever scans it can open every shared session on
  this Mac, with this Mac's tools. Show it only to your phone, and check
  that the phone shows the same check words before it pairs. The text form
  stays in the terminal's scrollback, so it is printed only with `--text`.
  """
  use Mix.Task

  alias Mix.Portal.Host
  alias Mix.Portal.QR
  alias Portal.Collab.Directory
  alias Portal.Collab.Link

  @usage "Usage: mix portal.pair [--new] [--name NAME] [--relay URL] " <>
           "[--fallback URL]... [--no-fallback] [--text]"

  @impl Mix.Task
  def run(args) do
    {opts, rest} =
      OptionParser.parse!(args,
        strict: [
          new: :boolean,
          name: :string,
          relay: :string,
          fallback: :keep,
          no_fallback: :boolean,
          text: :boolean
        ]
      )

    fallbacks = Keyword.get_values(opts, :fallback)

    if rest != [] or (opts[:no_fallback] && fallbacks != []), do: Mix.raise(@usage)

    before =
      case Host.load_config() do
        {:ok, config} -> config
        {:error, _} -> nil
      end

    config =
      case Host.ensure_config(config_opts(opts, fallbacks)) do
        {:ok, config} -> config
        {:error, sentence} -> Mix.raise(sentence)
      end

    code = Directory.pair_link(config.link, config.name, config.public_key, config.fallbacks)
    tell_changes(before, config, opts[:new] == true)

    Mix.shell().info(
      "Pair the phone with #{config.name}: scan it in Portal with [pair] (or with the phone's camera):"
    )

    QR.print(code, :m)

    if opts[:text], do: Mix.shell().info("Code: #{code}")

    Mix.shell().info("""
    Relay: #{relays(config)}
    Check words: #{Enum.join(Directory.check_words(config.link, config.public_key), " · ")} (the phone shows them before it pairs).
    Keep the code secret: it gives full control of this Mac's shared omp sessions.

    Next: mix portal.host (or mix portal.host --install to run it at login).
    """)
  end

  defp config_opts(opts, fallbacks) do
    base = Keyword.take(opts, [:new, :name, :relay])

    cond do
      opts[:no_fallback] -> Keyword.put(base, :fallbacks, [])
      fallbacks != [] -> Keyword.put(base, :fallbacks, fallbacks)
      true -> base
    end
  end

  defp tell_changes(_before, _config, true = _new?) do
    Mix.shell().info("""
    This is a new pairing code. Phones paired with this Mac before no
    longer see it: pair them again with this code. Links to sessions they
    already got still work: if the old code leaked, stop and start sharing
    in each omp session too (/collab).
    """)
  end

  defp tell_changes(nil, _config, false), do: :ok

  defp tell_changes(before, config, false) do
    cond do
      before.link.room_id != config.link.room_id ->
        Mix.shell().info("""
        This Mac moved to the relay #{Link.relay_host(config.link)}, in a new room.
        Phones paired with it before no longer see it: pair them again with this code.
        """)

      before.fallbacks != config.fallbacks ->
        Mix.shell().info("""
        The fallback relays changed. Phones paired before still reach this Mac on
        #{Link.relay_host(config.link)}: pair them again so they know the fallbacks too.
        """)

      true ->
        :ok
    end
  end

  defp relays(%{link: link, fallbacks: []}), do: Link.relay_host(link)

  defp relays(%{link: link, fallbacks: fallbacks}),
    do:
      "#{Link.relay_host(link)} (fallback #{Enum.map_join(fallbacks, ", ", &Link.origin_host/1)})"
end
