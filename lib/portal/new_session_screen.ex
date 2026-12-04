defmodule Portal.NewSessionScreen do
  @moduledoc """
  Starts a new session on a paired machine (mount params
  `%{room: directory_room}`): the agent, when the machine can start more
  than one (its listing's `agents`; omp to start with), one of the
  machine's recent folders (its listing's `folders`), an optional first
  message, then `Portal.Machines.new_session/4`. The screen shows it
  starting and opens it once the machine shares it (`{:machines_live,
  ...}`), over a fresh machines list and that machine's sessions, so back
  leads there.

  Only the machine's recent folders are offered: the machine sends no
  other folders, so there is no way to browse its disk from here.
  """
  use Mob.Screen

  alias Portal.Collab
  alias Portal.Machines
  alias Portal.ScreenParts, as: Parts
  alias Portal.Theme
  alias Portal.UI

  def mount(%{room: room}, _session, socket) do
    machine = Enum.find(Machines.subscribe(), &(&1.room == room))

    {:ok,
     Mob.Socket.assign(socket,
       room: room,
       machine: machine,
       cwd: first_folder(machine),
       agent: default_agent(machine),
       draft: "",
       sid: nil,
       line: nil
     )}
  end

  def render(%{machine: nil}) do
    UI.screen(Parts.bar("back", :back, "New session"), [
      UI.text("This phone isn't paired with that machine any more.",
        color: :muted,
        padding_top: 24
      )
    ])
  end

  def render(%{machine: m} = assigns) do
    UI.screen(
      Parts.bar("back", :back, "New session"),
      [
        UI.text("Starts on", size: :meta, color: :muted, padding_top: 24),
        UI.gap(2),
        Parts.machine_label(m.name, m.state == :online, :emphasis)
      ] ++ body(assigns),
      footer(assigns)
    )
  end

  def handle_info({:machines, machines}, socket) do
    machine = Enum.find(machines, &(&1.room == socket.assigns.room))
    cwd = socket.assigns.cwd || first_folder(machine)

    # Once started, the agent stays what was asked for.
    agent =
      if socket.assigns.sid || (machine && socket.assigns.agent in machine.agents),
        do: socket.assigns.agent,
        else: default_agent(machine)

    {:noreply, Mob.Socket.assign(socket, machine: machine, cwd: cwd, agent: agent)}
  end

  def handle_info({:tap, :back}, socket), do: {:noreply, Mob.Socket.pop_screen(socket)}

  def handle_info({:tap, {:folder, path}}, %{assigns: %{sid: nil}} = socket),
    do: {:noreply, Mob.Socket.assign(socket, :cwd, path)}

  def handle_info({:tap, {:agent, agent}}, %{assigns: %{sid: nil, machine: %{} = m}} = socket) do
    if agent in m.agents,
      do: {:noreply, Mob.Socket.assign(socket, :agent, agent)},
      else: {:noreply, socket}
  end

  def handle_info({:change, :first, value}, socket) when is_binary(value),
    do: {:noreply, Mob.Socket.assign(socket, :draft, value)}

  def handle_info({:tap, :start}, %{assigns: %{sid: nil, cwd: cwd}} = socket)
      when is_binary(cwd) do
    %{room: room, draft: draft, agent: agent} = socket.assigns

    case Machines.new_session(room, cwd, draft, agent) do
      {:ok, sid} -> {:noreply, Mob.Socket.assign(socket, sid: sid, line: nil)}
      {:error, sentence} -> {:noreply, Mob.Socket.assign(socket, :line, sentence)}
    end
  end

  def handle_info({:tap, :start}, %{assigns: %{sid: nil}} = socket),
    do: {:noreply, Mob.Socket.assign(socket, :line, "Pick a folder first.")}

  # Back to the form after the machine said it couldn't start it.
  def handle_info({:tap, :again}, socket),
    do: {:noreply, Mob.Socket.assign(socket, sid: nil, line: nil)}

  def handle_info(
        {:machines_live, room, sid, session},
        %{assigns: %{room: room, sid: sid}} = socket
      ) do
    m = socket.assigns.machine
    machine = %{room: room, name: m.name, sid: sid}

    case Collab.join(session.link, machine: machine) do
      {:ok, pid} ->
        {:noreply, Parts.home(socket, %{open: room, session: pid})}

      {:error, sentence} ->
        {:noreply, Mob.Socket.assign(socket, sid: nil, line: sentence)}
    end
  end

  def handle_info({:link, %{url: url}}, socket) when is_binary(url) do
    case Parts.follow(socket, url) do
      {:ok, socket} -> {:noreply, socket}
      {:error, sentence} -> {:noreply, Mob.Socket.assign(socket, :line, sentence)}
    end
  end

  # A tapped notification (Portal.Machines.open_notice/1).
  def handle_info({:open_route, route}, socket), do: {:noreply, Parts.home(socket, route)}

  def handle_info(_message, socket), do: {:noreply, socket}

  # ── helpers ──

  defp first_folder(%{folders: [%{path: path} | _]}), do: path
  defp first_folder(_machine), do: nil

  defp default_agent(%{agents: agents}) when agents != [],
    do: if("omp" in agents, do: "omp", else: hd(agents))

  defp default_agent(_machine), do: "omp"

  defp body(%{sid: nil} = assigns) do
    agents(assigns.machine, assigns.agent) ++
      [UI.section_label("Directory"), UI.rule()] ++
      folders(assigns.machine, assigns.cwd) ++
      [
        UI.section_label("First message, optional"),
        Parts.field(assigns.draft, :first, placeholder: "what should it work on", lines: 4)
      ] ++ line(assigns.line)
  end

  defp body(%{sid: sid, machine: m, cwd: cwd, agent: agent}) do
    new = Enum.find(m.new, &(&1.sid == sid))

    {headline, detail} =
      case new do
        %{starting: false, error: error} when is_binary(error) ->
          {"It didn't start.", error}

        _ ->
          {"Starting #{if agent != "omp", do: agent <> " "}in #{Parts.short_path(cwd)}…",
           "It opens here once #{m.name} shares it. This takes a few seconds."}
      end

    [
      UI.section_label("Directory"),
      UI.text(Parts.short_path(cwd), weight: :regular),
      UI.gap(20),
      Parts.card([
        UI.hstack([UI.square(new == nil or new.starting), UI.text(headline, weight: :regular)]),
        UI.text(detail, size: :meta, color: :muted)
      ])
    ]
  end

  # The agent to start, offered only when the machine can start more than
  # one: a machine with omp alone looks as it did before agents.
  defp agents(%{agents: [_, _ | _] = agents}, selected) do
    [UI.section_label("Agent"), UI.rule()] ++
      Enum.map(agents, &radio_row(&1, {:agent, &1}, &1 == selected))
  end

  defp agents(_machine, _selected), do: []

  defp folders(%{folders: []} = m, _cwd) do
    [
      UI.text(
        "#{m.name} hasn't sent any recent folders. " <>
          "Start #{Enum.join(m.agents, " or ")} in a folder there once, then try again.",
        color: :muted,
        padding_top: 14
      )
    ]
  end

  defp folders(m, cwd),
    do:
      Enum.map(
        m.folders,
        &radio_row(Parts.short_path(&1.path), {:folder, &1.path}, &1.path == cwd)
      )

  defp radio_row(label, tag, selected?) do
    ring = Theme.color(if selected?, do: :accent, else: :muted)

    # The 16 ring, and the 8 dot centred in it, filled when selected (the
    # text turns regular weight too, so colour isn't the only sign). No
    # padding on the ring: mob sizes a box after its padding, so a padded
    # 16 box draws 22 wide.
    dot = %{
      type: :box,
      props:
        %{width: 8, height: 8, fill_width: false, corner_radius: 4}
        |> Map.merge(if selected?, do: %{background: ring}, else: %{}),
      children: [UI.gap(6)]
    }

    radio = %{
      type: :box,
      props: %{
        width: 16,
        height: 16,
        fill_width: false,
        align: "center",
        border_color: ring,
        border_width: 1,
        corner_radius: 8
      },
      children: [dot]
    }

    %{
      type: :column,
      props: %{fill_width: true},
      children: [
        %{
          type: :box,
          props: %{
            fill_width: true,
            on_tap: {self(), tag},
            accessibility_role: "radio"
          },
          children: [
            %{
              type: :row,
              props: %{fill_width: true, height: 52, align: :center, gap: 12, padding_left: 4},
              children: [
                radio,
                UI.text(label,
                  weight: if(selected?, do: :regular, else: :light),
                  max_lines: 1,
                  flex: 1
                )
              ]
            }
          ]
        },
        UI.rule()
      ]
    }
  end

  defp footer(%{sid: nil}), do: [Parts.big_button("start session", :start, :primary)]

  defp footer(%{sid: sid, machine: m}) do
    case Enum.find(m.new, &(&1.sid == sid)) do
      %{starting: false, error: error} when is_binary(error) ->
        [Parts.big_button("try again", :again, :outline)]

      _ ->
        [Parts.big_button("back", :back, :plain)]
    end
  end

  defp line(nil), do: []
  defp line(text), do: [UI.text(text, color: :needs_you, padding_top: 16)]
end
