defmodule Portal.SessionsScreen do
  @moduledoc """
  One paired machine's sessions (`Portal.Machines`), mount params
  `%{room: directory_room}`:

    * Running: the machine's shared sessions; a tap joins one
      (`Portal.Collab.join/2`, tagged with the machine) and opens it;
    * sessions the machine is starting from `[new session]`;
    * Earlier: its saved sessions; a tap asks the machine to start one
      (`Portal.Machines.resume/2`), and the phone joins it once it is
      shared.

  `[forget]` drops the phone's link to a session it joined before.
  `[forget machine]` unpairs the machine. With `%{session: pid}` the joined
  session opens on top at once (after a pairing or a new session).

  A session of another agent than omp (pi) has the agent's name beside
  its title, small and dim; an omp session has none.
  """

  use Mob.Screen

  alias Portal.Collab
  alias Portal.Machines
  alias Portal.ScreenParts, as: Parts
  alias Portal.UI

  def mount(%{room: room} = params, _session, socket) do
    machines = Machines.subscribe()
    if is_pid(params[:session]), do: send(self(), {:show_live, params[:session]})

    {:ok,
     Mob.Socket.assign(socket,
       room: room,
       machine: Enum.find(machines, &(&1.room == room)),
       remembered: remembered(room),
       waiting: %{},
       confirm_forget: false,
       line: nil
     )}
  end

  def render(%{machine: nil}) do
    UI.screen(Parts.bar("machines", :back, nil), [
      UI.text("This phone isn't paired with that machine any more.",
        color: :muted,
        padding_top: 20
      )
    ])
  end

  def render(%{machine: m} = assigns) do
    online? = m.state == :online

    UI.screen(
      Parts.bar("machines", :back, Parts.machine_label(m.name, online?)),
      [UI.gap(20)] ++
        status(m) ++
        [UI.button("new session", :new_session, :outline, height: 52)] ++
        line(assigns.line) ++
        running(m, assigns) ++
        earlier(m, assigns) ++
        forget_machine(assigns.confirm_forget, m.name),
      [
        UI.text(
          "Sessions run on #{m.name}. Tap one to open it, or start a new one in a recent folder.",
          size: :meta,
          color: :muted
        )
      ]
    )
  end

  def handle_info({:show_live, pid}, socket),
    do: {:noreply, Parts.live(socket, pid, name(socket))}

  # A resume shows as starting until the machine's next list, which answers
  # it (starting, live, or an error).
  def handle_info({:machines, machines}, socket) do
    room = socket.assigns.room
    machine = Enum.find(machines, &(&1.room == room))
    seen = machine && machine.seen
    waiting = Map.filter(socket.assigns.waiting, fn {_sid, at} -> at == seen end)

    {:noreply,
     Mob.Socket.assign(socket,
       machine: machine,
       remembered: remembered(room),
       waiting: waiting
     )}
  end

  def handle_info({:tap, :back}, socket), do: {:noreply, Mob.Socket.pop_screen(socket)}

  def handle_info({:tap, :new_session}, %{assigns: %{machine: %{state: :online}}} = socket),
    do:
      {:noreply,
       Mob.Socket.push_screen(socket, Portal.NewSessionScreen, %{room: socket.assigns.room})}

  def handle_info({:tap, :new_session}, socket),
    do: {:noreply, say(socket, "#{name(socket)} is offline: start a session once it's back.")}

  def handle_info({:tap, {:open, collab_room}}, %{assigns: %{machine: %{} = m}} = socket) do
    case Enum.find(m.sessions, &(&1.link.room_id == collab_room)) do
      nil -> {:noreply, say(socket, "That session isn't shared any more.")}
      session -> {:noreply, join(socket, session)}
    end
  end

  def handle_info({:tap, {:resume, sid}}, %{assigns: %{machine: %{} = m}} = socket) do
    case Enum.find(m.stopped, &(&1.sid == sid)) do
      %{open: true, agent: "omp"} ->
        {:noreply, say(socket, "It's open in omp on #{m.name}. Run /collab there to share it.")}

      %{open: true, agent: agent} ->
        {:noreply,
         say(socket, "It's open in #{agent} on #{m.name}: close it there to start it here.")}

      %{starting: true} ->
        {:noreply, socket}

      %{} ->
        case Machines.resume(m.room, sid) do
          :ok ->
            {:noreply,
             socket
             |> Mob.Socket.assign(:waiting, Map.put(socket.assigns.waiting, sid, m.seen))
             |> say(nil)}

          {:error, sentence} ->
            {:noreply, say(socket, sentence)}
        end

      nil ->
        {:noreply, socket}
    end
  end

  # A session this screen asked for is live now: open it.
  def handle_info({:machines_live, room, sid, session}, %{assigns: %{room: room}} = socket) do
    socket = Mob.Socket.assign(socket, :waiting, Map.delete(socket.assigns.waiting, sid))
    {:noreply, join(socket, session)}
  end

  def handle_info({:tap, {:forget, collab_room}}, socket) do
    :ok = Collab.forget(collab_room)
    {:noreply, Mob.Socket.assign(socket, :remembered, remembered(socket.assigns.room))}
  end

  def handle_info({:tap, :forget_machine}, socket),
    do: {:noreply, Mob.Socket.assign(socket, :confirm_forget, true)}

  def handle_info({:tap, :keep_machine}, socket),
    do: {:noreply, Mob.Socket.assign(socket, :confirm_forget, false)}

  def handle_info({:tap, :forget_machine_yes}, socket) do
    :ok = Machines.forget(socket.assigns.room)
    {:noreply, Mob.Socket.pop_screen(socket)}
  end

  def handle_info({:link, %{url: url}}, socket) when is_binary(url) do
    case Parts.follow(socket, url) do
      {:ok, socket} -> {:noreply, socket}
      {:error, sentence} -> {:noreply, say(socket, sentence)}
    end
  end

  # A tapped notification (Portal.Machines.open_notice/1).
  def handle_info({:open_route, route}, socket), do: {:noreply, Parts.home(socket, route)}

  def handle_info(_message, socket), do: {:noreply, socket}

  # ── helpers ──

  defp join(socket, session) do
    m = socket.assigns.machine
    machine = %{room: socket.assigns.room, name: name(socket), sid: session.sid}

    case Collab.join(session.link, machine: machine) do
      {:ok, pid} -> socket |> say(nil) |> Parts.live(pid, m && m.name)
      {:error, sentence} -> say(socket, sentence)
    end
  end

  defp name(%{assigns: %{machine: %{name: name}}}), do: name
  defp name(_socket), do: "the machine"

  defp say(socket, sentence), do: Mob.Socket.assign(socket, :line, sentence)

  defp remembered(room), do: Enum.filter(Collab.list(), &(&1["machine_room"] == room))

  defp status(%{state: :online, error: nil}), do: []

  defp status(%{state: :online, error: error}),
    do: [UI.text(error, color: :needs_you, padding_bottom: 16)]

  defp status(%{state: :connecting, name: name}),
    do: [UI.text("Connecting to #{name}…", color: :muted, padding_bottom: 16)]

  defp status(%{state: :offline, name: name} = m) do
    why = if m.reason, do: ": #{m.reason}", else: ""

    [
      UI.text(
        "#{name} is offline#{why}. Is its Portal host running? (/portal host install in omp or pi) " <>
          "The list below is from when it was last seen.",
        color: :muted,
        padding_bottom: 16
      )
    ]
  end

  defp line(nil), do: []
  defp line(text), do: [UI.text(text, color: :needs_you, padding_top: 12)]

  defp running(m, assigns) do
    live_sids = MapSet.new(m.sessions, & &1.sid)

    starting =
      Enum.reject(m.new, &(&1.sid in live_sids))
      |> Enum.map(&new_row/1)

    rows = Enum.map(m.sessions, &live_row(&1, assigns.remembered)) ++ starting

    [UI.section_label("Running"), UI.rule()] ++
      if rows == [],
        do: [UI.text("No shared sessions right now.", color: :muted, padding_top: 14)],
        else: rows
  end

  defp live_row(s, remembered) do
    {word, color, filled?} =
      cond do
        s.input -> {"needs you", :needs_you, true}
        s.busy -> {"running", :accent, true}
        true -> {"idle", :muted, false}
      end

    forget =
      if Enum.any?(remembered, &(&1["room"] == s.link.room_id)),
        do: Parts.forget_button({:forget, s.link.room_id})

    Parts.item(
      {:open, s.link.room_id},
      [
        UI.hstack([
          UI.square(filled?, if(color == :muted, do: :accent, else: color)),
          agent_tag(s.agent),
          UI.text(s.title || "untitled", weight: :regular, max_lines: 1, flex: 1),
          UI.text(word, size: :meta, color: color)
        ]),
        sub(Parts.short_path(s.cwd))
      ],
      forget
    )
  end

  defp new_row(n) do
    {word, color} = if n.starting, do: {"starting…", :accent}, else: {"didn't start", :needs_you}

    Parts.item(nil, [
      UI.hstack([
        UI.square(false),
        agent_tag(n.agent),
        UI.text("new session", weight: :regular, flex: 1),
        UI.text(word, size: :meta, color: color)
      ]),
      sub(Parts.short_path(n.cwd)),
      if(is_binary(n.error), do: sub(n.error))
    ])
  end

  defp earlier(m, assigns) do
    rows = Enum.map(m.stopped, &stopped_row(&1, assigns))

    if rows == [],
      do: [],
      else: [UI.section_label("Earlier"), UI.rule()] ++ rows
  end

  defp stopped_row(s, assigns) do
    {word, color} = stopped_status(s, assigns)
    forget = forget_button(s, assigns)
    when_text = if s.modified, do: Parts.ago(s.modified)

    Parts.item(
      {:resume, s.sid},
      [
        UI.hstack([
          agent_tag(s.agent),
          UI.text(s.title || "untitled",
            weight: :regular,
            color: :text_soft,
            max_lines: 1,
            flex: 1
          ),
          UI.text(word, size: :meta, color: color)
        ]),
        sub(
          [Parts.short_path(s.cwd), when_text]
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.join(" · ")
        ),
        if(is_binary(s.error) and not s.starting, do: sub(s.error))
      ],
      forget
    )
  end

  defp stopped_status(s, assigns) do
    cond do
      s.open -> {"open on the machine", :muted}
      s.starting or Map.has_key?(assigns.waiting, s.sid) -> {"starting…", :accent}
      is_binary(s.error) -> {"didn't start", :needs_you}
      true -> {"saved", :muted}
    end
  end

  defp forget_button(s, assigns) do
    case Enum.find(assigns.remembered, &(&1["sid"] == s.sid)) do
      %{"room" => room} -> Parts.forget_button({:forget, room})
      nil -> nil
    end
  end

  # omp's sessions look as they did before agents: no tag.
  defp agent_tag("omp"), do: nil
  defp agent_tag(agent), do: UI.text(agent, size: :meta, color: :muted)

  defp sub(text), do: UI.text(text, size: :meta, color: :muted, padding_left: 16)

  defp forget_machine(false, _name),
    do: [UI.gap(28), UI.button("forget machine", :forget_machine, :plain)]

  defp forget_machine(true, name) do
    [
      UI.gap(28),
      Parts.card([
        UI.text("Forget #{name}?", weight: :regular),
        UI.text(
          "This phone stops listing its sessions and drops the links it kept for them. " <>
            "To see it again, pair again.",
          size: :meta,
          color: :muted
        ),
        UI.gap(8),
        UI.hstack([
          UI.button("forget", :forget_machine_yes, :needs_you, flex: 1),
          UI.button("keep", :keep_machine, :plain, flex: 1)
        ])
      ])
    ]
  end
end
