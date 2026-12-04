defmodule Portal.JoinScreen do
  @moduledoc """
  Confirms an omp Collab link (scanned, pasted, or opened by another app)
  before anything connects: the relay, what Portal knows of the session,
  and the access the link gives. A full link (it can prompt the agent,
  with the computer's tools and files) carries a warning; a view-only one
  doesn't. Mount params `%{link: Portal.Collab.Link.t()}`.

  `[join]` joins (`Portal.Collab.join/2`). When the link is one of a paired
  machine's sessions, the session is tagged with that machine and opens
  over its sessions list; otherwise it opens over the machines list, in
  the group of sessions joined by link.
  """
  use Mob.Screen

  alias Portal.Collab
  alias Portal.Collab.Link
  alias Portal.Machines
  alias Portal.ScreenParts, as: Parts
  alias Portal.UI

  def mount(%{link: %Link{} = link}, _session, socket) do
    {machine, session} = find_session(link.room_id)
    known = Enum.find(Collab.list(), &(&1["room"] == link.room_id)) || %{}

    {:ok,
     Mob.Socket.assign(socket,
       link: link,
       machine: machine,
       title: (session && session.title) || known["title"],
       cwd: (session && session.cwd) || known["cwd"],
       sid: session && session.sid,
       line: nil
     )}
  end

  def render(assigns) do
    link = assigns.link
    writable? = Link.writable?(link)
    title = if assigns.title, do: "Join #{assigns.title}?", else: "Join this session?"

    access =
      if writable?,
        do: UI.hstack([UI.square(true, :needs_you), UI.text("can prompt")], fill: false),
        else: UI.hstack([UI.square(false, :muted), UI.text("view only")], fill: false)

    rows =
      [
        Parts.kv("relay", UI.text(Link.relay_host(link) || "")),
        assigns.machine && Parts.kv("machine", UI.text(assigns.machine.name)),
        assigns.cwd && Parts.kv("directory", UI.text(Parts.short_path(assigns.cwd), max_lines: 1)),
        Parts.kv("access", access)
      ]
      |> Enum.reject(&is_nil/1)

    UI.screen(
      Parts.bar("back", :back, nil),
      [
        UI.text("Shared session", size: :meta, weight: :medium, color: :muted, padding_top: 28),
        heading(title),
        UI.text("Nothing connects until you tap join. Check that this is your own computer.",
          color: :text_soft,
          padding_top: 12
        ),
        UI.gap(28),
        UI.rule()
      ] ++ rows ++ warning(writable?) ++ line(assigns.line),
      [
        Parts.big_button("join", :join, :primary),
        Parts.big_button("cancel", :back, :plain)
      ]
    )
  end

  # 28pt over lines of the font's own height or more: JetBrains Mono's
  # ascent and descent run past 1.3 of its size, so a tighter line height
  # makes a wrapped title's lines touch.
  defp heading(title) do
    node = UI.text(title, size: :screen_title, padding_top: 6)
    put_in(node.props[:line_height], 1.35)
  end

  def handle_info({:tap, :join}, socket) do
    %{link: link, machine: machine, sid: sid} = socket.assigns

    opts =
      if machine, do: [machine: %{room: machine.room, name: machine.name, sid: sid}], else: []

    case Collab.join(link, opts) do
      {:ok, pid} when machine != nil ->
        {:noreply, Parts.home(socket, %{open: machine.room, session: pid})}

      {:ok, pid} ->
        {:noreply, Parts.home(socket, %{session: pid, machine: nil})}

      {:error, sentence} ->
        {:noreply, Mob.Socket.assign(socket, :line, sentence)}
    end
  end

  def handle_info({:tap, :back}, socket), do: {:noreply, Mob.Socket.pop_screen(socket)}

  # Another link opened while this one waits: it replaces this question.
  def handle_info({:link, %{url: url}}, socket) when is_binary(url) do
    case Portal.Links.handle(String.trim(url)) do
      {:collab, link} ->
        {:ok, socket} = mount(%{link: link}, %{}, socket)
        {:noreply, socket}

      _ ->
        case Parts.follow(socket, url) do
          {:ok, socket} -> {:noreply, socket}
          {:error, sentence} -> {:noreply, Mob.Socket.assign(socket, :line, sentence)}
        end
    end
  end

  # A tapped notification (Portal.Machines.open_notice/1).
  def handle_info({:open_route, route}, socket), do: {:noreply, Parts.home(socket, route)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp find_session(room_id) do
    Enum.find_value(Machines.snapshot(), {nil, nil}, fn m ->
      case Enum.find(m.sessions, &(&1.link.room_id == room_id)) do
        nil -> nil
        session -> {m, session}
      end
    end)
  end

  defp warning(false), do: []

  defp warning(true) do
    [
      UI.gap(20),
      Parts.card(
        [
          UI.text("This link can run commands", weight: :medium, color: :needs_you),
          UI.text(
            "Whoever holds it can prompt the agent on your computer, with its tools and files.",
            size: :detail,
            color: :text_soft
          )
        ],
        :needs_you
      )
    ]
  end

  defp line(nil), do: []
  defp line(text), do: [UI.text(text, color: :needs_you, padding_top: 16)]
end
