defmodule Portal.PairScreen do
  @moduledoc """
  Pairs the phone with a machine: scans the code `mix portal.pair` shows
  (camera permission first, then mob_scanner, through `Portal.Native`),
  shows the machine's name and its check words
  (`Portal.Collab.Directory.check_words/2`, the same the computer shows),
  and pairs (`Portal.Machines.pair/1`) once the screen lock confirms. A
  phone without biometrics pairs on a second, explicit `[pair]` tap, and
  the screen says so. Then the machine's sessions open, over a fresh
  machines list.

  A Collab link scanned here goes to `Portal.JoinScreen`. Mount params
  `%{pairing: pairing}` (a code opened by another app) start at the words.
  """
  use Mob.Screen

  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Machines
  alias Portal.ScreenParts, as: Parts
  alias Portal.Theme
  alias Portal.UI

  def mount(params, _session, socket) do
    socket =
      Mob.Socket.assign(socket,
        phase: :scan,
        pairing: nil,
        words: [],
        asked: false,
        no_lock: false,
        status: "The camera opens when you tap scan.",
        line: nil
      )

    case params do
      %{pairing: %{link: %Link{}} = pairing} -> {:ok, found(socket, pairing)}
      _ -> {:ok, socket}
    end
  end

  def render(assigns) do
    UI.screen(
      Parts.bar("back", :back, "Pair a machine"),
      [
        UI.text("Show the pairing code on your computer, then point the camera at it.",
          color: :text_soft,
          padding_top: 24
        ),
        UI.text("On the computer, in the portal folder: mix portal.pair",
          size: :meta,
          color: :muted,
          padding_top: 4
        ),
        UI.gap(24)
      ] ++ body(assigns) ++ line(assigns.line),
      footer(assigns)
    )
  end

  def handle_info({:tap, :scan}, socket) do
    case Portal.Native.impl().request_camera() do
      :ok -> {:noreply, status(socket, "Allow the camera to scan the code.")}
      {:error, _} -> {:noreply, status(socket, "The camera isn't available on this device.")}
    end
  end

  def handle_info({:permission, :camera, :granted}, socket) do
    case Portal.Native.impl().scan() do
      :ok -> {:noreply, status(socket, "looking for a code")}
      {:error, _} -> {:noreply, status(socket, "The scanner couldn't open.")}
    end
  end

  def handle_info({:permission, :camera, _denied}, socket),
    do: {:noreply, status(socket, "No camera access: allow it in Settings, then scan again.")}

  def handle_info({:scan, :result, %{value: text}}, socket) when is_binary(text),
    do: {:noreply, scanned(socket, text)}

  def handle_info({:scan, :cancelled}, socket), do: {:noreply, status(socket, "Scan cancelled.")}

  def handle_info({:scan, :permission_denied}, socket),
    do: {:noreply, status(socket, "No camera access: allow it in Settings, then scan again.")}

  def handle_info({:scan, _other}, socket),
    do: {:noreply, status(socket, "The scanner couldn't open.")}

  # Opened by another app while this screen shows.
  def handle_info({:link, %{url: url}}, socket) when is_binary(url),
    do: {:noreply, scanned(socket, url)}

  # Without biometrics, the second tap on [pair] is the confirmation.
  def handle_info({:tap, :pair}, %{assigns: %{phase: :confirm, no_lock: true}} = socket),
    do: {:noreply, pair(socket)}

  def handle_info({:tap, :pair}, %{assigns: %{phase: :confirm, pairing: p}} = socket) do
    case Portal.Native.impl().authenticate("Pair with #{p.name}") do
      :ok -> {:noreply, Mob.Socket.assign(socket, asked: true, line: nil)}
      {:error, _} -> {:noreply, no_lock(socket)}
    end
  end

  # Only the confirmation asked for the code on screen counts: a new code
  # (`found/2`) or cancel clears `asked`.
  def handle_info({:biometric, :success}, %{assigns: %{phase: :confirm, asked: true}} = socket),
    do: {:noreply, pair(socket)}

  def handle_info({:biometric, :failure}, %{assigns: %{asked: true}} = socket) do
    {:noreply,
     Mob.Socket.assign(socket, asked: false, line: "Not confirmed. Tap pair to try again.")}
  end

  def handle_info({:biometric, :not_available}, %{assigns: %{asked: true}} = socket),
    do: {:noreply, no_lock(socket)}

  def handle_info({:tap, :rescan}, socket),
    do:
      {:noreply,
       Mob.Socket.assign(socket, phase: :scan, pairing: nil, words: [], asked: false, line: nil)}

  def handle_info({:tap, :back}, socket), do: {:noreply, Mob.Socket.pop_screen(socket)}

  # A tapped notification (Portal.Machines.open_notice/1).
  def handle_info({:open_route, route}, socket), do: {:noreply, Parts.home(socket, route)}

  def handle_info(_message, socket), do: {:noreply, socket}

  # ── helpers ──

  defp scanned(socket, text) do
    case Portal.Links.handle(String.trim(text)) do
      {:mac, pairing} ->
        found(socket, pairing)

      {:collab, link} ->
        Mob.Socket.push_screen(socket, Portal.JoinScreen, %{link: link})

      {:error, sentence} ->
        socket
        |> Mob.Socket.assign(phase: :scan, pairing: nil, words: [], asked: false)
        |> status(sentence)
    end
  end

  defp found(socket, %{link: link, public_key: key} = pairing) do
    Mob.Socket.assign(socket,
      phase: :confirm,
      pairing: pairing,
      words: Directory.check_words(link, key),
      asked: false,
      no_lock: socket.assigns.no_lock,
      line: nil
    )
  end

  defp no_lock(socket) do
    Mob.Socket.assign(socket,
      asked: false,
      no_lock: true,
      line:
        "This phone can't confirm with Face ID or a fingerprint. " <>
          "If the words match your computer, tap pair again to pair without it."
    )
  end

  defp pair(%{assigns: %{pairing: %{link: link} = pairing}} = socket) do
    case Machines.pair(pairing) do
      :ok -> Parts.home(socket, %{open: link.room_id})
      {:error, sentence} -> Mob.Socket.assign(socket, asked: false, line: sentence)
    end
  end

  defp status(socket, text), do: Mob.Socket.assign(socket, status: text, line: nil)

  defp body(%{phase: :scan, status: status}) do
    [
      %{
        type: :row,
        props: %{fill_width: true},
        children: [
          UI.push(),
          %{
            type: :box,
            props: %{
              width: 280,
              height: 280,
              fill_width: false,
              background: Theme.color(:panel),
              border_color: Theme.color(:accent),
              border_width: 1
            },
            children: [
              %{
                type: :column,
                props: %{fill_width: true, fill_height: true, padding: 24},
                children: [
                  UI.push(),
                  UI.text(status, size: :meta, color: :muted, align: :center),
                  UI.push()
                ]
              }
            ]
          },
          UI.push()
        ]
      }
    ]
  end

  defp body(%{phase: :confirm, pairing: p, words: words}) do
    [
      Parts.card([
        UI.hstack([
          UI.square(true),
          UI.text("Code found", size: :meta, weight: :medium, color: :accent)
        ]),
        UI.text(p.name, size: :title, weight: :regular, padding_top: 2),
        UI.text("Check these words match your computer",
          size: :meta,
          color: :muted,
          padding_top: 8
        ),
        UI.text(Enum.join(words, " · "), size: :emphasis, weight: :regular),
        UI.text(relays(p), size: :meta, color: :muted, padding_top: 8)
      ]),
      UI.text(
        "Pair only with your own computer: this phone can then open every session it shares, " <>
          "with its tools and files.",
        size: :meta,
        color: :muted,
        padding_top: 12
      )
    ]
  end

  # The connection the code carries: its relay and the fallbacks, by host.
  defp relays(%{link: link} = p) do
    case Enum.map(Map.get(p, :fallbacks, []), &URI.parse(&1).host) do
      [] -> "relay #{Link.relay_host(link)}"
      hosts -> "relay #{Link.relay_host(link)} · fallback #{Enum.join(hosts, ", ")}"
    end
  end

  defp footer(%{phase: :scan}),
    do: [
      Parts.big_button("scan code", :scan, :primary),
      Parts.big_button("cancel", :back, :plain)
    ]

  defp footer(%{phase: :confirm}),
    do: [
      Parts.big_button("pair", :pair, :primary),
      Parts.big_button("cancel", :rescan, :plain)
    ]

  defp line(nil), do: []
  defp line(text), do: [UI.text(text, color: :needs_you, padding_top: 16)]
end
