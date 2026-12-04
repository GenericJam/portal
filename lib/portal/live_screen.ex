defmodule Portal.LiveScreen do
  @moduledoc """
  One omp session, live: the host's transcript in omp's terminal style, a
  composer to steer it, and the host's questions in a bottom sheet.

  Mounted with `%{session: pid, machine: name_or_nil}` (a
  `Portal.Collab.Session` and the paired machine it runs on). It subscribes,
  takes a snapshot and applies the session's events as they come
  (`Portal.Collab.Session`). The transcript is a `Portal.Transcript`. Which
  chunks are open is kept here, by chunk id, so it survives new entries
  and a new snapshot.

  `[leave]` leaves the room and pops back. Back pops without leaving: the
  session closes on its own a minute after its last viewer goes.
  """
  use Mob.Screen

  alias Portal.Collab.Session
  alias Portal.Markdown
  alias Portal.Theme
  alias Portal.Transcript
  alias Portal.UI

  # Chunks rendered at once. `[show earlier]` adds this many more.
  @window 200
  @tick 1_000

  @impl true
  def mount(%{session: pid} = params, _session, socket) do
    Process.monitor(pid)

    socket =
      Mob.Socket.assign(socket,
        session: pid,
        machine: params[:machine],
        title: nil,
        model: "remote",
        status: :idle,
        queued: 0,
        remote: %{
          phase: :connecting,
          title: nil,
          cwd: nil,
          read_only: true,
          reason: nil,
          questions: []
        },
        seq: 0,
        transcript: Transcript.new(),
        streaming: nil,
        open: %{all: false, flipped: MapSet.new()},
        window: @window,
        draft: "",
        error: nil,
        running: %{},
        now: now(),
        ticking: false,
        choice: nil,
        editor: "",
        ask_hint: nil,
        hidden_asks: MapSet.new()
      )

    try do
      :ok = Session.subscribe(pid)
      {:ok, load(socket, Session.snapshot(pid))}
    catch
      :exit, _ -> {:ok, gone(socket)}
    end
  end

  # ── state ──

  defp load(socket, snap) do
    Mob.Socket.assign(socket,
      title: snap.remote.title || snap.title,
      model: snap.model,
      status: snap.status,
      queued: snap.queued,
      remote: snap.remote,
      seq: snap.seq,
      transcript: Transcript.new(snap.entries),
      streaming: snap.streaming,
      running: %{}
    )
  end

  # The session process is gone: it stopped, or was gone before the mount.
  defp gone(socket) do
    remote = socket.assigns.remote
    reason = if remote.phase == :ended, do: remote.reason, else: "the session stopped"

    Mob.Socket.assign(socket,
      status: :idle,
      streaming: nil,
      running: %{},
      remote: %{remote | phase: :ended, reason: reason, questions: []}
    )
  end

  # ── events ──

  @impl true
  def handle_info({:collab, _room, %{seq: seq}}, socket) when seq <= socket.assigns.seq,
    do: {:noreply, socket}

  def handle_info({:collab, _room, event}, socket) do
    socket = socket |> Mob.Socket.assign(:seq, event.seq) |> on_event(event) |> arm_tick()
    {:noreply, socket}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{assigns: %{session: pid}} = socket),
    do: {:noreply, gone(socket)}

  def handle_info(:tick, socket) do
    socket = Mob.Socket.assign(socket, ticking: false, now: now())
    {:noreply, arm_tick(socket)}
  end

  def handle_info({:tap, :leave}, socket) do
    call(socket, &Session.leave/1)
    {:noreply, Mob.Socket.pop_screen(socket)}
  end

  def handle_info({:tap, {:chunk, id}}, socket) do
    open = socket.assigns.open

    flipped =
      if id in open.flipped,
        do: MapSet.delete(open.flipped, id),
        else: MapSet.put(open.flipped, id)

    {:noreply, Mob.Socket.assign(socket, :open, %{open | flipped: flipped})}
  end

  def handle_info({:tap, :toggle_all}, socket) do
    all = not all_open?(socket.assigns.open)
    {:noreply, Mob.Socket.assign(socket, :open, %{all: all, flipped: MapSet.new()})}
  end

  def handle_info({:tap, :earlier}, socket),
    do: {:noreply, Mob.Socket.update(socket, :window, &(&1 + @window))}

  def handle_info({:change, :draft, value}, socket),
    do: {:noreply, Mob.Socket.assign(socket, :draft, value)}

  def handle_info({:submit, :draft}, socket), do: {:noreply, send_draft(socket)}
  def handle_info({:tap, :send}, socket), do: {:noreply, send_draft(socket)}

  def handle_info({:tap, :stop}, socket) do
    call(socket, &Session.stop/1)
    {:noreply, socket}
  end

  def handle_info({:tap, {:option, req_id, index}}, socket),
    do: {:noreply, Mob.Socket.assign(socket, choice: {req_id, index}, ask_hint: nil)}

  def handle_info({:change, :editor, value}, socket),
    do: {:noreply, Mob.Socket.assign(socket, :editor, value)}

  def handle_info({:tap, {:answer, req_id}}, socket) do
    case question(socket.assigns) do
      %{"reqId" => ^req_id} = q -> {:noreply, answer(socket, q)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:tap, {:not_now, req_id}}, socket) do
    socket = reply(socket, req_id, nil)
    {:noreply, socket}
  end

  # The sheet swiped away: it stays down until the transcript's `[answer]`.
  def handle_info({:dismiss, :ask}, socket) do
    case question(socket.assigns) do
      %{"reqId" => req_id} ->
        {:noreply, Mob.Socket.update(socket, :hidden_asks, &MapSet.put(&1, req_id))}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_info({:tap, {:reopen, req_id}}, socket),
    do: {:noreply, Mob.Socket.update(socket, :hidden_asks, &MapSet.delete(&1, req_id))}

  # A tapped notification (Portal.Machines.open_notice/1).
  def handle_info({:open_route, route}, socket),
    do: {:noreply, Portal.ScreenParts.home(socket, route)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp on_event(socket, %{type: :remote_resync}) do
    case call(socket, &Session.snapshot/1) do
      %{} = snap -> load(socket, snap)
      _error -> socket
    end
  end

  defp on_event(socket, %{type: :remote_status, remote: remote}),
    do: Mob.Socket.assign(socket, remote: remote, title: remote.title || socket.assigns.title)

  defp on_event(socket, %{type: :message_start}), do: Mob.Socket.assign(socket, :streaming, "")

  defp on_event(socket, %{type: :message_update, delta: delta}) when is_binary(delta),
    do: Mob.Socket.update(socket, :streaming, &((&1 || "") <> delta))

  defp on_event(socket, %{type: :message_end, entry: entry}) do
    socket = Mob.Socket.update(socket, :transcript, &Transcript.append(&1, entry))

    case entry do
      %{"message" => %{"role" => "assistant"}} ->
        Mob.Socket.assign(socket, :streaming, nil)

      %{"message" => %{"role" => "toolResult", "toolCallId" => id}} ->
        Mob.Socket.update(socket, :running, &Map.delete(&1, id))

      _ ->
        socket
    end
  end

  defp on_event(socket, %{type: :agent_start}), do: Mob.Socket.assign(socket, :status, :running)

  defp on_event(socket, %{type: :agent_end}),
    do: Mob.Socket.assign(socket, status: :idle, streaming: nil, running: %{})

  defp on_event(socket, %{type: :tool_execution_start, seq: seq} = e) do
    id = if is_binary(e.id) and e.id != "", do: e.id, else: "seq#{seq}"
    tool = %{id: id, name: e.name, arguments: e.arguments, started: now()}

    socket
    |> Mob.Socket.update(:running, &Map.put(&1, id, tool))
    |> Mob.Socket.assign(:now, now())
  end

  defp on_event(socket, %{type: :tool_execution_end, id: id}),
    do: Mob.Socket.update(socket, :running, &Map.delete(&1, id))

  defp on_event(socket, %{type: :model_change, model: model}),
    do: Mob.Socket.assign(socket, :model, model)

  defp on_event(socket, %{type: :queue} = e),
    do:
      Mob.Socket.assign(socket, :queued, length(e.steering) + length(Map.get(e, :follow_up, [])))

  defp on_event(socket, _event), do: socket

  # Running tools show a live duration: a tick a second while there are any.
  defp arm_tick(%{assigns: %{ticking: false, running: running}} = socket)
       when map_size(running) > 0 do
    Process.send_after(self(), :tick, @tick)
    Mob.Socket.assign(socket, :ticking, true)
  end

  defp arm_tick(socket), do: socket

  defp send_draft(socket) do
    text = String.trim(socket.assigns.draft)

    if text == "" do
      socket
    else
      case call(socket, &Session.prompt(&1, text)) do
        :ok -> Mob.Socket.assign(socket, draft: "", error: nil)
        {:error, reason} -> Mob.Socket.assign(socket, :error, "couldn't send: " <> why(reason))
      end
    end
  end

  defp answer(socket, %{"kind" => "select", "reqId" => req_id} = q) do
    case socket.assigns.choice do
      {^req_id, index} -> reply(socket, req_id, Enum.at(q["options"], index)["value"])
      _ -> Mob.Socket.assign(socket, :ask_hint, "pick one first")
    end
  end

  defp answer(socket, %{"reqId" => req_id}), do: reply(socket, req_id, socket.assigns.editor)

  defp reply(socket, req_id, value) do
    case call(socket, &Session.answer(&1, req_id, value)) do
      {:error, reason} when reason in [:read_only, :not_connected] ->
        Mob.Socket.assign(socket, :ask_hint, "couldn't answer: " <> why(reason))

      # :ok, or another device answered first.
      _ ->
        Mob.Socket.assign(socket, choice: nil, editor: "", ask_hint: nil)
    end
  end

  defp why(:read_only), do: "this link is view only"
  defp why(:not_connected), do: "not connected to the host"
  defp why(reason), do: to_string(reason)

  # A call to the session, which may have stopped since the screen mounted.
  defp call(socket, fun) do
    fun.(socket.assigns.session)
  catch
    :exit, _ -> {:error, :not_connected}
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp all_open?(%{all: all, flipped: flipped}), do: all and MapSet.size(flipped) == 0

  defp open?(%{all: all, flipped: flipped}, id), do: all != MapSet.member?(flipped, id)

  # The question the sheet shows: the host's first, when this phone can
  # answer it and hasn't put it aside.
  defp question(%{remote: %{phase: :live, read_only: false, questions: [q | _]}} = a),
    do: if(MapSet.member?(a.hidden_asks, q["reqId"]), do: nil, else: q)

  defp question(_assigns), do: nil

  defp waiting(%{remote: %{phase: :live, questions: [q | _]} = remote}),
    do: if(remote.read_only, do: :watching, else: q)

  defp waiting(_assigns), do: nil

  # ── render ──

  @impl true
  def render(assigns) do
    bg = Theme.color(:bg)

    ~MOB"""
    <Column fill_width={true} fill_height={true} background={bg}>
      {host_bar(assigns)}
      <Scroll anchor="bottom" weight={1} background={bg}>
        <Column
          fill_width={true}
          padding_top={4}
          padding_left={16}
          padding_right={16}
          padding_bottom={16}
          gap={6}
        >
          {transcript(assigns)}
        </Column>
      </Scroll>
      {status_line(assigns)}
      {footer(assigns)}
      {ask_sheet(assigns, question(assigns))}
    </Column>
    """
  end

  defp host_bar(a) do
    remote = a.remote

    {filled, color} =
      case remote.phase do
        :live -> {true, :accent}
        :ended -> {false, :muted}
        _ -> {false, :accent}
      end

    meta = Enum.reject([a.machine, short_path(remote.cwd), connection(remote)], &is_nil/1)

    [
      %{
        type: :row,
        props: %{
          fill_width: true,
          align: :center,
          padding_top: 8,
          padding_bottom: 8,
          padding_left: 16,
          padding_right: 8
        },
        children: [
          %{
            type: :column,
            props: %{weight: 1, gap: 2},
            children: [
              UI.hstack([
                UI.square(filled, color),
                UI.text(a.title || "session", weight: :medium, max_lines: 1, flex: 1)
              ]),
              UI.text(Enum.join(meta, " · "), size: :meta, color: :muted, max_lines: 1)
            ]
          },
          UI.button("leave", :leave, :plain, fill: false)
        ]
      },
      UI.rule()
    ]
  end

  defp connection(%{phase: :ended}), do: "ended"
  defp connection(%{phase: :reconnecting}), do: "reconnecting…"
  defp connection(%{phase: :connecting}), do: "connecting…"
  defp connection(%{phase: :loading}), do: "loading…"
  defp connection(%{read_only: true}), do: "view only"
  defp connection(_remote), do: "live"

  # The host's absolute path with its home as `~` (macOS and Linux homes).
  defp short_path(nil), do: nil

  defp short_path(path) do
    case Regex.run(~r{^/(?:Users|home)/[^/]+(/.*)?$}, path) do
      [_] -> "~"
      [_, rest] -> "~" <> rest
      nil -> path
    end
  end

  defp transcript(a) do
    live = %{streaming: a.streaming, running: running(a.running), now: a.now}
    {hidden, chunks} = Transcript.tail(a.transcript, live, a.window)
    waiting = waiting(a)
    dim = is_map(waiting)

    toggle =
      if Enum.any?(chunks, &Transcript.collapsible?/1) do
        label = if all_open?(a.open), do: "[collapse all]", else: "[expand all]"

        [
          %{
            type: :row,
            props: %{fill_width: true},
            children: [UI.push(), small_button(label, :toggle_all)]
          }
        ]
      else
        []
      end

    earlier =
      if hidden > 0,
        do: [small_button("[show earlier · #{hidden} more]", :earlier)],
        else: []

    toggle ++ earlier ++ Enum.map(chunks, &chunk(&1, a.open, dim)) ++ waiting_line(waiting, a)
  end

  defp running(running), do: running |> Map.values() |> Enum.sort_by(& &1.started)

  defp waiting_line(nil, _a), do: []

  defp waiting_line(:watching, _a),
    do: [
      UI.text("└ the host is waiting for an answer",
        size: :detail,
        color: :muted,
        padding_left: 18
      )
    ]

  defp waiting_line(q, a) do
    line = UI.text("└ waiting for you", size: :detail, color: :muted, padding_left: 18)

    if MapSet.member?(a.hidden_asks, q["reqId"]),
      do: [UI.hstack([line, UI.button("answer", {:reopen, q["reqId"]}, :needs_you, fill: false)])],
      else: [line]
  end

  # A muted 12-point text button, a touch target tall.
  defp small_button(label, tag) do
    %{
      type: :box,
      props: %{
        on_tap: {self(), tag},
        accessibility_role: "button",
        fill_width: false,
        padding_left: 4,
        padding_right: 4
      },
      children: [
        %{
          type: :row,
          props: %{height: 48, align: :center},
          children: [UI.text(label, size: :meta, color: :muted)]
        }
      ]
    }
  end

  defp c(true, _color), do: :muted
  defp c(false, color), do: color

  defp chunk(%{kind: :user} = ch, _open, dim) do
    prompt =
      UI.hstack(
        [
          UI.text("›", color: c(dim, :accent), weight: :regular),
          UI.text(ch.text, color: c(dim, :text), weight: :regular, flex: 1)
        ],
        gap: 10
      )

    images =
      if ch.images > 0, do: [result_line("└ #{plural(ch.images, "image")}", :muted)], else: []

    item(ch.id, [prompt | images], padding_bottom: 6)
  end

  defp chunk(%{kind: :assistant} = ch, _open, dim) do
    item(ch.id, Markdown.nodes(ch.blocks, dim: dim), padding_top: 4, padding_bottom: 4, gap: 6)
  end

  # Thinking is muted already, so it looks the same dimmed.
  defp chunk(%{kind: :thinking} = ch, open, _dim) do
    open? = open?(open, ch.id)

    duration =
      if ch.duration,
        do: [UI.text(Transcript.format_duration(ch.duration), size: :meta, color: :muted)],
        else: []

    head =
      [chevron(open?), UI.text("thinking", size: :detail, color: :muted, italic: true)] ++
        if(open?,
          do: [UI.push()],
          else: [UI.text(ch.preview, size: :detail, color: :muted, max_lines: 1, flex: 1)]
        ) ++ duration

    body =
      if open?,
        do: [
          UI.text(ch.text,
            size: :detail,
            color: :muted,
            italic: true,
            padding_left: 22,
            padding_bottom: 10
          )
          |> put_prop(:line_height, 1.65)
        ],
        else: []

    item(ch.id, [header(ch.id, head) | body])
  end

  defp chunk(%{kind: :tools} = ch, open, dim) do
    open? = open?(open, ch.id)
    failed = Transcript.tools_failed(ch)

    head =
      [
        chevron(open?),
        UI.square(true, c(dim, :accent)),
        UI.text(Transcript.tools_title(ch), size: :detail, color: c(dim, :text), weight: :medium)
      ] ++
        if(failed > 0,
          do: [UI.text("· #{failed} failed", size: :detail, color: c(dim, :needs_you))],
          else: []
        ) ++
        if(open?,
          do: [],
          else: [
            UI.text(Transcript.tools_preview(ch),
              size: :detail,
              color: :muted,
              max_lines: 1,
              flex: 1
            )
          ]
        )

    body =
      if open?,
        do: [
          %{
            type: :column,
            props: %{fill_width: true, gap: 4, padding_left: 22, padding_bottom: 10},
            children: Enum.flat_map(ch.calls, &tool_call(&1, dim))
          }
        ],
        else: []

    item(ch.id, [header(ch.id, head) | body])
  end

  defp chunk(%{kind: :running} = ch, _open, dim) do
    item(
      ch.id,
      [
        UI.hstack(
          [
            UI.square(false, c(dim, :accent)),
            UI.text(ch.name, size: :detail, color: c(dim, :text), weight: :medium),
            UI.text(ch.summary, size: :detail, color: :muted, max_lines: 1, flex: 1)
          ],
          gap: 10
        ),
        result_line("└ running · " <> Transcript.format_duration(ch.elapsed), :muted)
        |> put_prop(:padding_left, 18)
      ],
      padding_top: 4
    )
  end

  defp chunk(%{kind: :notice} = ch, _open, dim) do
    {text, color} =
      case ch.level do
        :error -> {"error · " <> ch.text, c(dim, :needs_you)}
        _ -> {ch.text, :muted}
      end

    item(ch.id, [UI.text(text, size: :detail, color: color)], padding_top: 2, padding_bottom: 2)
  end

  defp tool_call(call, dim) do
    name =
      UI.hstack([
        UI.text(call.name, size: :detail, color: c(dim, :text), weight: :medium),
        UI.text(call.summary, size: :detail, color: :muted, max_lines: 1, flex: 1)
      ])

    [put_prop(name, :padding_top, 4) | result_lines(call.result, dim)]
  end

  defp result_lines(nil, _dim), do: [result_line("└ no result yet", :muted)]

  defp result_lines(%{error: true, lines: lines}, dim) do
    first = List.first(lines)
    [result_line(if(first, do: "└ error · " <> first, else: "└ error"), c(dim, :needs_you))]
  end

  defp result_lines(%{lines: [], more: 0}, _dim), do: [result_line("└ no output", :muted)]

  defp result_lines(%{lines: lines, more: more}, _dim) do
    shown =
      lines
      |> Enum.with_index()
      |> Enum.map(fn {line, i} ->
        result_line(if(i == 0, do: "└ ", else: "  ") <> line, :muted)
      end)

    if more > 0,
      do: shown ++ [result_line("  … #{plural(more, "more line")}", :muted)],
      else: shown
  end

  defp result_line(text, color),
    do: UI.text(text, size: :detail, color: color, max_lines: 1, padding_left: 12)

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  defp chevron(true), do: UI.text("▾", size: :detail, color: :muted)
  defp chevron(false), do: UI.text("▸", size: :detail, color: :muted)

  # A chunk's tappable header row, a touch target tall.
  defp header(id, children) do
    %{
      type: :box,
      props: %{on_tap: {self(), {:chunk, id}}, accessibility_role: "button", fill_width: true},
      children: [
        %{
          type: :row,
          props: %{fill_width: true, height: 48, align: :center, gap: 8},
          children: children
        }
      ]
    }
  end

  defp put_prop(node, key, value), do: %{node | props: Map.put(node.props, key, value)}

  defp item(id, children, opts \\ []) do
    %{
      type: :column,
      props: Map.merge(%{id: id, fill_width: true}, Map.new(opts)),
      children: children
    }
  end

  defp status_line(a) do
    right = Enum.join([a.model | if(a.queued > 0, do: ["#{a.queued} queued"], else: [])], " · ")

    [
      UI.rule(),
      %{
        type: :row,
        props: %{
          fill_width: true,
          align: :center,
          gap: 8,
          padding_top: 8,
          padding_bottom: 8,
          padding_left: 16,
          padding_right: 16
        },
        children: [
          UI.text(short_path(a.remote.cwd) || "",
            size: :meta,
            color: :muted,
            max_lines: 1,
            flex: 1
          ),
          UI.text(right, size: :meta, color: :muted, max_lines: 1)
        ]
      }
    ]
  end

  defp footer(%{remote: %{phase: :ended} = remote}) do
    reason = if remote.reason, do: "ended · " <> remote.reason, else: "ended"

    [
      %{
        type: :column,
        props: %{
          fill_width: true,
          gap: 8,
          padding_top: 8,
          padding_left: 16,
          padding_right: 16,
          padding_bottom: 24
        },
        children: [
          UI.text(reason, size: :meta, color: :muted),
          UI.button("leave", :leave, :secondary)
        ]
      }
    ]
  end

  defp footer(%{remote: %{read_only: true}}) do
    [
      %{
        type: :column,
        props: %{
          fill_width: true,
          padding_top: 8,
          padding_left: 16,
          padding_right: 16,
          padding_bottom: 24
        },
        children: [
          UI.text("view only: this link can watch the session but not prompt it",
            size: :meta,
            color: :muted
          )
        ]
      }
    ]
  end

  defp footer(a) do
    field = %{
      type: :text_field,
      props: %{
        value: a.draft,
        placeholder: "steer or follow up",
        on_change: {self(), :draft},
        on_submit: {self(), :draft},
        return_key: :send,
        weight: 1,
        background: Theme.color(:bg),
        text_color: Theme.color(:text),
        placeholder_color: Theme.color(:muted),
        caret_color: Theme.color(:accent),
        border_width: 0,
        # Android's own inset is wide: the text should sit right after the `›`.
        padding: 4,
        underline: false,
        font: :default,
        text_size: Theme.size(:base)
      },
      children: []
    }

    box = %{
      type: :box,
      props: %{
        fill_width: true,
        border_color: Theme.color(:line_strong),
        border_width: 1,
        padding_left: 12,
        padding_right: 12
      },
      children: [
        %{
          type: :row,
          # No fixed height: Android's text field is taller than 48 with its
          # own insets, and a 48-tall row clips its text out of sight.
          props: %{fill_width: true, align: :center, gap: 10},
          children: [UI.text("›", color: :accent), field]
        }
      ]
    }

    stop = if a.status == :running, do: [UI.button("stop", :stop, :needs_you, flex: 1)], else: []
    error = if a.error, do: [UI.text(a.error, size: :meta, color: :needs_you)], else: []

    [
      %{
        type: :column,
        props: %{
          fill_width: true,
          gap: 8,
          padding_top: 8,
          padding_left: 16,
          padding_right: 16,
          padding_bottom: 24
        },
        children:
          error ++
            [
              box,
              UI.hstack(stop ++ [UI.button("send", :send, :light, flex: 1)])
            ]
      }
    ]
  end

  # ── the host's question ──

  defp ask_sheet(_a, nil), do: []

  defp ask_sheet(a, q) do
    req_id = q["reqId"]
    kind = q["kind"]

    title =
      case {q["title"], kind} do
        {"", "select"} -> "Pick one"
        {"", _} -> "Write an answer"
        {title, _} -> title
      end

    body =
      if kind == "select",
        do: options(q, a.choice),
        else: [editor(a.editor)]

    hint = if a.ask_hint, do: [UI.text(a.ask_hint, size: :meta, color: :needs_you)], else: []

    content = [
      UI.rule(:needs_you),
      %{
        type: :scroll,
        props: %{weight: 1, background: Theme.color(:panel)},
        children: [
          %{
            type: :column,
            props: %{
              fill_width: true,
              padding_top: 20,
              padding_left: 16,
              padding_right: 16,
              padding_bottom: 24
            },
            children:
              [
                UI.hstack([
                  UI.square(true, :needs_you),
                  UI.text("The host asks", size: :meta, color: :needs_you, weight: :medium)
                ]),
                UI.text(title, size: :title, weight: :regular, padding_top: 8, padding_bottom: 16)
              ] ++
                body ++
                hint ++
                [
                  UI.gap(16),
                  UI.hstack([
                    UI.button("answer", {:answer, req_id}, :amber_fill, flex: 1, height: 52),
                    UI.button("not now", {:not_now, req_id}, :secondary, flex: 1, height: 52)
                  ])
                ]
          }
        ]
      }
    ]

    [
      Mob.UI.sheet(content,
        id: "ask-#{req_id}",
        detents: [:medium, :large],
        on_dismiss: {self(), :ask},
        background: Theme.color(:panel)
      )
    ]
  end

  defp options(q, choice) do
    rows =
      q["options"]
      |> Enum.with_index()
      |> Enum.map(fn {o, i} ->
        picked = choice == {q["reqId"], i}

        label =
          [UI.text(o["label"], weight: if(picked, do: :regular, else: :light))] ++
            if o["description"] != "",
              do: [UI.text(o["description"], size: :meta, color: :muted)],
              else: []

        %{
          type: :column,
          props: %{fill_width: true},
          children: [
            %{
              type: :box,
              props: %{
                on_tap: {self(), {:option, q["reqId"], i}},
                accessibility_role: "button",
                fill_width: true,
                padding_left: 4,
                padding_right: 4
              },
              children: [
                %{
                  type: :row,
                  props: %{
                    fill_width: true,
                    align: :center,
                    gap: 12,
                    padding_top: 14,
                    padding_bottom: 14
                  },
                  children: [
                    if(picked,
                      do: UI.text("◉", size: :emphasis, color: :needs_you),
                      else: UI.text("○", size: :emphasis, color: :muted)
                    ),
                    %{type: :column, props: %{weight: 1, gap: 2}, children: label}
                  ]
                }
              ]
            },
            UI.rule()
          ]
        }
      end)

    [UI.rule() | rows]
  end

  defp editor(value) do
    %{
      type: :text_field,
      props: %{
        value: value,
        on_change: {self(), :editor},
        lines: 5,
        fill_width: true,
        background: Theme.color(:bg),
        text_color: Theme.color(:text),
        placeholder_color: Theme.color(:muted),
        border_color: Theme.color(:line_strong),
        border_width: 1,
        underline: false,
        padding: 12,
        font: :default,
        text_size: Theme.size(:base)
      },
      children: []
    }
  end
end
