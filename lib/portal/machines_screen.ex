defmodule Portal.MachinesScreen do
  @moduledoc """
  The home screen: every paired machine (`Portal.Machines`) with whether it
  is online and how many sessions it runs, the sessions joined by a link
  that belong to no paired machine (`Portal.Collab.list_by_machine/0`),
  `[pair]`, and joining a shared session by a pasted link.

  A link another app opens Portal with (`{:link, %{url: url}}`) leads to
  `Portal.PairScreen` (a pairing code) or `Portal.JoinScreen` (a Collab
  link), where the user confirms it.

  Mount params `%{open: room}` open that machine's sessions next, and
  `%{session: pid, machine: name}` (with or without `open`) the joined
  session on top (`Portal.ScreenParts.home/2`).

  Mounting with a machine paired lets `Portal.Machines` ask for the
  notifications permission (once). A tapped notification goes to
  `Portal.Machines`, which sends the screen showing `{:open_route, route}`.
  Every screen answers it with `Portal.ScreenParts.home/2`.
  """
  use Mob.Screen

  alias Portal.Collab
  alias Portal.Machines
  alias Portal.ScreenParts, as: Parts
  alias Portal.UI

  def mount(params, _session, socket) do
    machines = Machines.subscribe()
    if machines != [], do: Machines.prompt_notifications()
    route = Map.take(params, [:open, :session, :machine])
    if route[:open] || route[:session], do: send(self(), {:route, route})

    {:ok,
     Mob.Socket.assign(socket,
       machines: machines,
       linked: linked(),
       link_open: false,
       draft: "",
       line: nil
     )}
  end

  def render(assigns) do
    UI.screen(
      UI.top_bar(mark(), UI.button("pair", :pair, :accent, fill: false)),
      [UI.section_label("Your machines"), UI.rule()] ++
        machine_rows(assigns.machines) ++
        linked_rows(assigns.linked) ++
        [
          UI.gap(24),
          UI.text(
            "The agent and its files stay on the machine. Portal only shows and steers the session.",
            size: :detail,
            color: :muted
          )
        ] ++ link_form(assigns) ++ line(assigns.line),
      [UI.button("join a shared session by link", :join_by_link, :plain)]
    )
  end

  # A pairing done or a session joined elsewhere: on to the machine, then
  # the session, one screen at a time (only the screen showing navigates).
  def handle_info({:route, %{open: room} = route}, socket) when is_binary(room) do
    params = %{room: room} |> put_session(route[:session])
    {:noreply, Mob.Socket.push_screen(socket, Portal.SessionsScreen, params)}
  end

  def handle_info({:route, %{session: pid} = route}, socket) when is_pid(pid),
    do: {:noreply, Parts.live(socket, pid, route[:machine])}

  def handle_info({:machines, machines}, socket),
    do: {:noreply, Mob.Socket.assign(socket, machines: machines, linked: linked())}

  def handle_info({:tap, :pair}, socket),
    do: {:noreply, Mob.Socket.push_screen(socket, Portal.PairScreen, %{})}

  def handle_info({:tap, {:machine, room}}, socket),
    do: {:noreply, Mob.Socket.push_screen(socket, Portal.SessionsScreen, %{room: room})}

  def handle_info({:tap, {:linked, room}}, socket) do
    case Collab.open(room) do
      {:ok, pid} -> {:noreply, Parts.live(socket, pid, nil)}
      {:error, sentence} -> {:noreply, say(socket, sentence)}
    end
  end

  def handle_info({:tap, {:forget_linked, room}}, socket) do
    :ok = Collab.forget(room)
    {:noreply, Mob.Socket.assign(socket, linked: linked())}
  end

  def handle_info({:tap, :join_by_link}, socket),
    do: {:noreply, Mob.Socket.assign(socket, link_open: not socket.assigns.link_open, line: nil)}

  def handle_info({:change, :link, value}, socket) when is_binary(value),
    do: {:noreply, Mob.Socket.assign(socket, :draft, value)}

  def handle_info({:submit, :link}, socket), do: {:noreply, follow(socket, socket.assigns.draft)}

  def handle_info({:tap, :open_link}, socket),
    do: {:noreply, follow(socket, socket.assigns.draft)}

  def handle_info({:tap, :paste}, socket) do
    case Portal.Native.impl().paste() do
      {:ok, text} ->
        {:noreply, socket |> Mob.Socket.assign(:draft, text) |> follow(text)}

      :empty ->
        {:noreply, say(socket, "The clipboard is empty.")}

      {:error, _} ->
        {:noreply, say(socket, "Can't read the clipboard here: paste into the field.")}
    end
  end

  def handle_info({:link, %{url: url}}, socket) when is_binary(url),
    do: {:noreply, follow(socket, url)}

  # A tap that launched the app comes here when Portal.Machines hasn't
  # registered for notifications (yet).
  def handle_info({:notification, %{presentation: :tap, data: data}}, socket) do
    :ok = Machines.open_notice(data)
    {:noreply, socket}
  end

  def handle_info({:open_route, route}, socket), do: {:noreply, Parts.home(socket, route)}

  def handle_info(_message, socket), do: {:noreply, socket}

  # ── helpers ──

  defp follow(socket, text) do
    case Parts.follow(socket, text) do
      {:ok, socket} -> Mob.Socket.assign(socket, link_open: false, draft: "", line: nil)
      {:error, sentence} -> say(socket, sentence)
    end
  end

  defp say(socket, sentence), do: Mob.Socket.assign(socket, :line, sentence)

  defp put_session(params, pid) when is_pid(pid), do: Map.put(params, :session, pid)
  defp put_session(params, _), do: params

  defp linked do
    case List.keyfind(Collab.list_by_machine(), nil, 0) do
      {nil, records} -> records
      nil -> []
    end
  end

  defp mark do
    UI.hstack(
      [
        UI.text("|>", size: 17, weight: :medium),
        UI.text("○", size: 17, color: :accent, weight: :medium),
        UI.text("portal", size: 17, weight: :regular)
      ],
      fill: false,
      gap: 6
    )
  end

  defp machine_rows([]) do
    [
      UI.text(
        "No machines yet. On your computer, install Portal's plugin in omp or pi " <>
          "(see genericjam.com/portal), run /portal pair, then tap [pair] and scan the code.",
        color: :muted,
        padding_top: 14
      )
    ]
  end

  defp machine_rows(machines), do: Enum.map(machines, &machine_row/1)

  defp machine_row(m) do
    online? = m.state == :online

    Parts.item({:machine, m.room}, [
      UI.hstack([
        Parts.machine_label(m.name, online?, :emphasis),
        UI.push(),
        UI.text(state_word(m), size: :meta, color: if(online?, do: :accent, else: :muted))
      ]),
      UI.text(detail(m), size: :meta, color: :muted, padding_left: 16)
    ])
  end

  # A machine reached through a fallback relay says which, in words.
  defp state_word(%{state: :online, via: via}) when is_binary(via), do: "online · via #{via}"
  defp state_word(%{state: :online}), do: "online"
  defp state_word(%{state: :connecting}), do: "connecting…"
  defp state_word(%{state: :offline}), do: "offline"

  defp detail(%{state: :online, error: error}) when is_binary(error), do: error

  defp detail(%{state: :online, sessions: sessions}) do
    running = Enum.count(sessions, & &1.busy)
    activity = if running > 0, do: "#{running} running", else: "idle"
    Parts.count(length(sessions), "session") <> " · " <> activity
  end

  defp detail(%{state: :connecting}), do: "looking for it"
  defp detail(%{seen: seen}) when is_integer(seen), do: "last seen " <> Parts.ago(seen)
  defp detail(%{reason: reason}) when is_binary(reason), do: reason
  defp detail(_m), do: "not reachable"

  defp linked_rows([]), do: []

  defp linked_rows(records) do
    [UI.section_label("Joined by link"), UI.rule()] ++
      Enum.map(records, fn r ->
        Parts.item(
          {:linked, r["room"]},
          [
            UI.hstack([
              UI.square(r["live"] == true),
              UI.text(r["title"] || r["room"], weight: :regular, max_lines: 1, flex: 1),
              if(r["live"], do: UI.text("joined", size: :meta, color: :accent))
            ]),
            UI.text(
              [Parts.short_path(r["cwd"]), r["relay"]]
              |> Enum.reject(&(&1 in [nil, ""]))
              |> Enum.join(" · "),
              size: :meta,
              color: :muted,
              padding_left: 16
            )
          ],
          Parts.forget_button({:forget_linked, r["room"]})
        )
      end)
  end

  defp link_form(%{link_open: false}), do: []

  defp link_form(%{draft: draft}) do
    [
      UI.section_label("Shared session link"),
      Parts.field(draft, :link, placeholder: "paste an omp collab link"),
      UI.gap(8),
      UI.hstack([
        UI.button("paste", :paste, :outline, flex: 1),
        UI.button("open", :open_link, :primary, flex: 1)
      ]),
      UI.text("Nothing connects until you confirm on the next screen.",
        size: :meta,
        color: :muted,
        padding_top: 8
      )
    ]
  end

  defp line(nil), do: []
  defp line(text), do: [UI.text(text, color: :needs_you, padding_top: 16)]
end
