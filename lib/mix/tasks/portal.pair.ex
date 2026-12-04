defmodule Mix.Tasks.Portal.Pair do
  @shortdoc "Pairs the phone with this Mac once, to list its shared omp sessions"
  @moduledoc """
  Shows the QR that pairs Portal on the phone with this Mac:

      mix portal.pair                 # the Mac's pairing code
      mix portal.pair --name "Studio" # the name the phone shows
      mix portal.pair --new           # a new code: phones paired before must pair again
      mix portal.pair --relay wss://relay.example
      mix portal.pair --text          # also print the code as text

  Once paired, the phone lists every shared omp session on this Mac and
  joins one with a tap, while `mix portal.host` runs (`--install` runs it
  at login). The code is made once and kept in
  `~/.config/portal/mac_host.json` (`Mix.Portal.Host`): showing it again
  shows the same code. A running `mix portal.host` moves to a new code
  within seconds.

  The code is a secret: whoever scans it can open every shared session on
  this Mac, with this Mac's tools. Show it only to your phone, and check
  that the phone shows the same check words before it pairs. The text form
  stays in the terminal's scrollback, so it is printed only with `--text`.
  """
  use Mix.Task

  alias Mix.Portal.Host
  alias Mix.Portal.QR
  alias Portal.Collab.Directory

  @impl Mix.Task
  def run(args) do
    {opts, rest} =
      OptionParser.parse!(args,
        strict: [new: :boolean, name: :string, relay: :string, text: :boolean]
      )

    if rest != [],
      do: Mix.raise("Usage: mix portal.pair [--new] [--name NAME] [--relay URL] [--text]")

    config =
      case Host.ensure_config(Keyword.delete(opts, :text)) do
        {:ok, config} -> config
        {:error, sentence} -> Mix.raise(sentence)
      end

    code = Directory.pair_link(config.link, config.name, config.public_key)

    if opts[:new] do
      Mix.shell().info("""
      This is a new pairing code. Phones paired with this Mac before no
      longer see it: pair them again with this code. Links to sessions they
      already got still work: if the old code leaked, stop and start sharing
      in each omp session too (/collab).
      """)
    end

    Mix.shell().info(
      "Pair the phone with #{config.name}: scan it in Portal with [pair] (or with the phone's camera):"
    )

    QR.print(code, :m)

    if opts[:text], do: Mix.shell().info("Code: #{code}")

    Mix.shell().info("""
    Check words: #{Enum.join(Directory.check_words(config.link, config.public_key), " · ")} (the phone shows them before it pairs).
    Keep the code secret: it gives full control of this Mac's shared omp sessions.

    Next: mix portal.host (or mix portal.host --install to run it at login).
    """)
  end
end
