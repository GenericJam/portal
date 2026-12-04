defmodule Mix.Tasks.Portal.Push do
  @shortdoc "Shows the push notification setup, and sends a test push"
  @moduledoc """
  Shows how this Mac pushes to each platform (its own credentials in
  `~/.config/portal/push/`, else the push relay; see `Mix.Portal.Push`) and
  how many phones registered for pushes in each paired room. Never prints a
  token.

      mix portal.push          # the setup
      mix portal.push --test   # and a test notification to every registered phone

  `--test` sends `Portal test` / `push works · <Mac name>` to each stored
  token and prints whether each one worked. A token the push service says
  is gone is dropped.
  """
  use Mix.Task

  alias Mix.Portal.Host
  alias Mix.Portal.Push

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [test: :boolean])
    if rest != [], do: Mix.raise("Usage: mix portal.push [--test]")

    shell = Mix.shell()
    config = config!()
    path = Push.tokens_path(Host.config_path())
    tokens = Push.load_tokens(path)
    routes = Push.routes()

    shell.info("Push credentials in #{Push.dir()}, push relay: #{relay()}")
    shell.info("  Android (FCM): #{route(routes[:android])}")
    shell.info("  iOS (APNs): #{route(routes[:ios])}")

    if tokens == %{},
      do: shell.info("No phone registered for pushes yet: open Portal on the phone."),
      else: show_tokens(shell, tokens, config.link.room_id)

    if opts[:test], do: test(config, tokens, path)
  end

  defp route(:local), do: "this Mac's credentials"
  defp route(:relay), do: "the push relay"
  defp route(nil), do: "no"

  # Without the user and password a relay URL may carry.
  defp relay do
    case Push.relay_url() do
      nil -> "off"
      url -> url |> URI.parse() |> Map.put(:userinfo, nil) |> URI.to_string()
    end
  end

  defp config! do
    case Host.load_config() do
      {:ok, config} -> config
      {:error, :missing} -> Mix.raise("This Mac isn't paired yet: run mix portal.pair first.")
      {:error, sentence} -> Mix.raise(sentence)
    end
  end

  # This pairing's room first. Counts only: a token is a secret.
  defp show_tokens(shell, tokens, current) do
    for {room, entries} <- Enum.sort_by(tokens, fn {room, _} -> room != current end) do
      which = if room == current, do: "this pairing", else: "an older pairing"
      shell.info("Phones of #{which}: #{counts(entries)}")
    end
  end

  defp counts(entries) do
    Enum.map_join([:android, :ios], ", ", fn platform ->
      "#{Enum.count(entries, &(&1.platform == platform))} #{platform}"
    end)
  end

  defp test(config, tokens, path) do
    shell = Mix.shell()
    routes = Push.start()

    if routes == %{},
      do:
        Mix.raise(
          "No push credentials and the push relay is off: see the README's Notifications."
        )

    payload = %{title: "Portal test", body: "push works · #{config.name}"}

    kept =
      for {room, entries} <- tokens, into: %{} do
        data = %{"machine" => room, "kind" => "test"}

        kept =
          entries
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {entry, n} ->
            send_test(shell, entry, n, routes, Map.put(payload, :data, data))
          end)

        {room, kept}
      end

    if kept != tokens do
      case Push.save_tokens(path, kept) do
        :ok -> :ok
        {:error, sentence} -> shell.error(sentence)
      end
    end
  end

  # The token is kept unless the push service says it is gone.
  defp send_test(shell, entry, n, routes, payload) do
    label = "#{entry.platform} phone #{n}"

    if Map.has_key?(routes, entry.platform) do
      tested(shell, label, entry, Push.send(entry.token, entry.platform, payload, routes))
    else
      shell.info("#{label}: skipped (no #{entry.platform} credentials, push relay off)")
      [entry]
    end
  end

  defp tested(shell, label, entry, :ok) do
    shell.info("#{label}: ok")
    [entry]
  end

  defp tested(shell, label, entry, {:error, reason}) do
    text = Push.describe(reason, entry.token)

    if Push.dead?(reason) do
      shell.info("#{label}: error: #{text} (dropped it)")
      []
    else
      shell.info("#{label}: error: #{text}")
      [entry]
    end
  end
end
