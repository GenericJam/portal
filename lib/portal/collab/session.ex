defmodule Portal.Collab.Session do
  @moduledoc """
  One remote omp session on this phone: a guest in an omp Collab room
  (`Portal.Collab`). The agent runs on the host computer, with the host's
  tools and files; this process only mirrors the transcript and passes the
  user's prompts and interrupts on.

  A screen `subscribe/2`s, takes a `snapshot/1` (`t:snapshot/0`), then
  follows the events sent as `{:collab, room, event}`:

    * `%{type: :remote_resync}`: the transcript was replaced (a complete
      snapshot after joining or reconnecting); take a new snapshot;
    * `%{type: :remote_status, remote: info}`: the connection or the host's
      state changed (`t:info/0`);
    * `%{type: :message_start}`, `%{type: :message_update, kind: :text,
      delta: text}`: an assistant reply streams;
    * `%{type: :message_end, entry: entry}`: an entry to show (it ends a
      stream when it is the reply);
    * `%{type: :agent_start}`, `%{type: :agent_end, reason: :done |
      :stopped}`: a run starts or ends on the host;
    * `%{type: :tool_execution_start | :tool_execution_end, ...}`,
      `%{type: :retry, ...}`, `%{type: :compaction_start, ...}`,
      `%{type: :model_change, model: text}`, `%{type: :queue, steering: [..]}`
      (`Portal.Collab.Translate.event/1`).

  Every event carries `:seq`, increasing; a snapshot's `:seq` is the last
  event it already contains, so a subscriber that takes a new snapshot drops
  the events with a `:seq` at or below it that were already in its mailbox.

  While an assistant reply streams, other entries (notices, another guest's
  prompt) are held and shown after it, so a reply is never split.

  Host select/editor questions (`ui-request`) are kept in `info.questions`
  (at most #{10}) and answered with `answer/3`. Everything from the host
  goes through `Portal.Collab.Translate`, which checks its shape.

  Prompts are refused (`{:error, :read_only}`) on a view-only link and
  (`{:error, :not_connected}`) while not joined. With no subscriber for a
  minute the session closes its connection and stops; the stored link
  (`Portal.Collab.Store`) lets it rejoin.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Portal.Collab.Link
  alias Portal.Collab.Store
  alias Portal.Collab.Translate
  alias Portal.Collab.Wire

  @welcome_timeout 30_000
  @progress_timeout 30_000
  @idle_stop 60_000
  @max_questions 10
  # The transcript kept on the phone: the newest entries, a few thousand.
  @max_entries 5_000
  @max_held 200
  # A host can't make this process take the app's memory: past this many
  # words (256 MB on a 64-bit BEAM, large binaries counted) it is killed,
  # and the chat says so.
  @max_heap_words 32_000_000

  @type phase :: :connecting | :loading | :live | :reconnecting | :ended
  @type info :: %{
          room: String.t(),
          relay: String.t(),
          title: String.t() | nil,
          cwd: String.t() | nil,
          phase: phase(),
          read_only: boolean(),
          reason: String.t() | nil,
          participants: non_neg_integer(),
          questions: [map()]
        }

  @type snapshot :: %{
          room: String.t(),
          title: String.t() | nil,
          model: String.t(),
          status: :running | :idle,
          entries: [map()],
          streaming: String.t() | nil,
          queued: non_neg_integer(),
          remote: info(),
          seq: non_neg_integer()
        }

  # ── API ──

  @doc """
  Starts a session for `opts[:link]` (an `Portal.Collab.Link`). Options:
  `:name` (the guest name the host shows, default `"Portal"`), `:machine`
  (`%{room: directory room id, name: machine name}`, the paired machine the
  session runs on, and optionally `sid:` omp's session id, kept with its
  record as `"machine_room"`, `"machine"` and `"sid"`), `:socket` (the transport module,
  `Portal.Collab.Socket`), `:register` (a name), and for tests
  `:welcome_timeout`, `:progress_timeout`, `:idle_stop` (ms).
  """
  def start_link(opts) do
    gen_opts = if opts[:register], do: [name: opts[:register]], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Tags the session with the paired machine it runs on (`%{room:, name:}`,
  optionally `sid:`), kept with its record (`Portal.Collab.Store`) once the host welcomes it.
  """
  @spec set_machine(GenServer.server(), %{
          :room => String.t(),
          :name => String.t(),
          optional(:sid) => String.t() | nil
        }) :: :ok
  def set_machine(session, %{room: room, name: name} = machine)
      when is_binary(room) and is_binary(name),
      do: GenServer.call(session, {:set_machine, machine})

  @doc "The connection and host state (`t:info/0`)."
  @spec info(GenServer.server()) :: info()
  def info(session), do: GenServer.call(session, :info)

  @doc "Sends `pid` the session's events (`{:collab, room, event}`) until it unsubscribes or exits."
  @spec subscribe(GenServer.server(), pid()) :: :ok
  def subscribe(session, pid \\ self()), do: GenServer.call(session, {:subscribe, pid})

  @doc "Stops sending `pid` events."
  @spec unsubscribe(GenServer.server(), pid()) :: :ok
  def unsubscribe(session, pid \\ self()), do: GenServer.call(session, {:unsubscribe, pid})

  @doc "The transcript and state now (`t:snapshot/0`)."
  @spec snapshot(GenServer.server()) :: snapshot()
  def snapshot(session), do: GenServer.call(session, :snapshot)

  @doc "Sends `text` to the host as the user's prompt."
  @spec prompt(GenServer.server(), String.t()) :: :ok | {:error, atom()}
  def prompt(session, text) when is_binary(text), do: GenServer.call(session, {:prompt, text})

  @doc "Interrupts the host's run."
  @spec stop(GenServer.server()) :: :ok
  def stop(session), do: GenServer.call(session, :stop)

  @doc "True when the session runs with exactly this link (same room, key and token)."
  @spec same_link?(GenServer.server(), Link.t()) :: boolean()
  def same_link?(session, %Link{} = link), do: GenServer.call(session, {:same_link?, link})

  @doc "Answers the host's question `req_id` (a string; `nil` cancels)."
  @spec answer(GenServer.server(), integer(), String.t() | nil) :: :ok | {:error, atom()}
  def answer(session, req_id, value), do: GenServer.call(session, {:answer, req_id, value})

  @doc "Leaves the room now (the process stays, ended, until its last viewer goes)."
  @spec leave(GenServer.server()) :: :ok
  def leave(session), do: GenServer.call(session, :leave)

  # ── GenServer ──

  @impl true
  def init(opts) do
    %Link{} = link = Keyword.fetch!(opts, :link)
    Process.flag(:trap_exit, true)

    Process.flag(:max_heap_size, %{
      size: @max_heap_words,
      kill: true,
      error_logger: true,
      include_shared_binaries: true
    })

    socket_mod =
      opts[:socket] || Application.get_env(:portal, :collab_socket, Portal.Collab.Socket)

    {:ok, socket} = socket_mod.start_link(link.ws_url, link.key, self())

    {:ok,
     %{
       link: link,
       room: link.room_id,
       name: opts[:name] || "Portal",
       machine: opts[:machine],
       socket_mod: socket_mod,
       socket: socket,
       timeouts: %{
         welcome: opts[:welcome_timeout] || @welcome_timeout,
         progress: opts[:progress_timeout] || @progress_timeout,
         idle: opts[:idle_stop] || @idle_stop
       },
       phase: :connecting,
       reason: nil,
       read_only: not Link.writable?(link),
       welcomed: false,
       title: nil,
       cwd: nil,
       host: %{},
       entries: [],
       pending: nil,
       stream: nil,
       held: [],
       subs: %{},
       questions: [],
       seq: 0,
       timer: nil,
       idle: nil
     }}
  end

  # The room key and write token stay out of crash reports (and so out of
  # the log ring the phone's agent can read).
  @impl true
  def format_status(status),
    do: Map.update(status, :state, nil, &Map.put(&1, :link, :redacted))

  @impl true
  def handle_call({:set_machine, machine}, _from, s) do
    s = %{s | machine: machine}
    if s.welcomed, do: remember(s)
    {:reply, :ok, s}
  end

  def handle_call({:subscribe, pid}, _from, s) do
    s = cancel_idle(s)
    subs = Map.put_new_lazy(s.subs, pid, fn -> Process.monitor(pid) end)
    {:reply, :ok, %{s | subs: subs}}
  end

  def handle_call({:unsubscribe, pid}, _from, s), do: {:reply, :ok, drop_sub(s, pid)}

  def handle_call(:snapshot, _from, s) do
    snap = %{
      room: s.room,
      title: s.title,
      model: model(s),
      status: status(s),
      entries: Enum.reverse(s.entries),
      streaming: if(s.stream && s.stream != "", do: s.stream),
      queued: s.host["queuedMessageCount"] || 0,
      remote: info_of(s),
      seq: s.seq
    }

    {:reply, snap, s}
  end

  def handle_call(:info, _from, s), do: {:reply, info_of(s), s}
  def handle_call({:same_link?, link}, _from, s), do: {:reply, link == s.link, s}

  def handle_call({:prompt, text}, _from, s) do
    case writable(s) do
      :ok -> {:reply, send_frame(s, %{t: "prompt", text: text}), s}
      error -> {:reply, error, s}
    end
  end

  def handle_call(:stop, _from, s) do
    if writable(s) == :ok, do: send_frame(s, %{t: "abort"})
    {:reply, :ok, s}
  end

  def handle_call({:answer, req_id, value}, _from, s) do
    cond do
      writable(s) != :ok ->
        {:reply, writable(s), s}

      not Enum.any?(s.questions, &(&1["reqId"] == req_id)) ->
        {:reply, {:error, :no_question}, s}

      true ->
        frame =
          if is_nil(value),
            do: %{t: "ui-response", reqId: req_id},
            else: %{t: "ui-response", reqId: req_id, value: value}

        send_frame(s, frame)
        {:reply, :ok, s |> drop_question(req_id) |> status_event()}
    end
  end

  def handle_call(:leave, _from, s), do: {:reply, :ok, finish(s, "you left the session")}

  @impl true
  def handle_info({:collab_socket, socket, msg}, %{socket: socket} = s),
    do: {:noreply, on_socket(msg, s)}

  def handle_info({:collab_socket, _old, _msg}, s), do: {:noreply, s}

  def handle_info({:DOWN, _ref, :process, pid, _}, s), do: {:noreply, drop_sub(s, pid)}

  # Only the timer armed last counts: an earlier one's message may already be
  # in the mailbox when it is replaced.
  def handle_info({:timeout, :welcome, ref}, %{timer: {:welcome, _, ref}, welcomed: false} = s),
    do: {:noreply, finish(s, "the host didn't answer (timed out)")}

  def handle_info({:timeout, :progress, ref}, %{timer: {:progress, _, ref}, pending: %{}} = s),
    do: {:noreply, finish(s, "timed out loading the session")}

  def handle_info({:timeout, _which, _ref}, s), do: {:noreply, s}

  def handle_info(:idle_stop, %{subs: subs} = s) when map_size(subs) == 0, do: {:stop, :normal, s}
  def handle_info(:idle_stop, s), do: {:noreply, s}

  def handle_info({:EXIT, socket, _reason}, %{socket: socket} = s) do
    s = %{s | socket: nil}
    {:noreply, if(s.phase == :ended, do: s, else: finish(s, "the connection stopped"))}
  end

  def handle_info({:EXIT, _pid, _reason}, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    if s.socket, do: s.socket_mod.close(s.socket)
    :ok
  end

  # ── socket messages ──

  defp on_socket(:open, s) do
    send_frame(s, Wire.hello(s.name, s.link.write_token))
    phase = if s.welcomed, do: :reconnecting, else: :connecting
    %{s | phase: phase} |> arm(:welcome) |> status_event()
  end

  defp on_socket({:frame, frame}, s), do: on_frame(frame, s)

  defp on_socket({:control, %{"t" => "room-closed"}}, s),
    do: s |> add_notice("info", "the host closed the room; waiting for it to reopen")

  defp on_socket({:control, _msg}, s), do: s

  defp on_socket({:closed, reason, true}, %{phase: phase} = s) when phase != :ended do
    %{s | phase: :reconnecting, pending: nil, reason: reason}
    |> end_stream()
    |> cancel_timer()
    |> status_event()
  end

  defp on_socket({:closed, reason, false}, s), do: finish(%{s | socket: nil}, reason)
  defp on_socket(_msg, s), do: s

  # ── host frames ──

  defp on_frame(%{"t" => "welcome"} = f, s) do
    header = if is_map(f["header"]), do: f["header"], else: %{}
    host = host_state(f["state"])

    s = %{
      s
      | welcomed: true,
        read_only: f["readOnly"] == true or not Link.writable?(s.link),
        title: host["sessionName"] || Translate.label(header["title"]),
        cwd: host["cwd"] || Translate.label(header["cwd"]),
        host: host,
        questions: [],
        stream: nil,
        held: [],
        reason: nil
    }

    remember(s)

    case f["entryCount"] do
      n when is_integer(n) and n > 0 ->
        %{s | phase: :loading, pending: %{rev: [], count: 0, live: [], total: n}}
        |> arm(:progress)
        |> status_event()

      _ ->
        %{s | phase: :live, pending: nil, entries: []} |> cancel_timer() |> resync()
    end
  end

  defp on_frame(%{"t" => "snapshot-chunk", "entries" => entries} = f, %{pending: %{} = p} = s)
       when is_list(entries) do
    p = %{p | rev: Enum.reverse(entries, p.rev), count: p.count + length(entries)}

    if f["final"] == true or p.count >= p.total do
      # Both lists are newest first: live entries came after the snapshot.
      shown =
        (p.live ++ p.rev) |> Enum.reverse() |> Enum.flat_map(&List.wrap(Translate.entry(&1)))

      %{
        s
        | phase: :live,
          pending: nil,
          entries: shown |> Enum.take(-@max_entries) |> Enum.reverse()
      }
      |> cancel_timer()
      |> resync()
    else
      %{s | pending: p} |> arm(:progress)
    end
  end

  defp on_frame(%{"t" => "entry", "entry" => entry}, %{pending: %{} = p} = s),
    do: %{s | pending: %{p | live: [entry | p.live]}}

  defp on_frame(%{"t" => "entry", "entry" => entry}, s) do
    case Translate.entry(entry) do
      nil -> s
      e -> if assistant?(e), do: s |> append(e) |> end_stream(), else: show(s, e)
    end
  end

  defp on_frame(%{"t" => "event", "event" => %{} = event}, %{phase: :live} = s),
    do: on_event(event, s)

  defp on_frame(%{"t" => "event"}, s), do: s

  defp on_frame(%{"t" => "state", "state" => %{} = raw}, s) do
    old = s.host
    host = host_state(raw)

    %{s | host: host, title: host["sessionName"] || s.title, cwd: host["cwd"] || s.cwd}
    |> model_changed(old["model"] != host["model"])
    |> queue_changed(old["queuedMessageCount"] != host["queuedMessageCount"])
    |> streaming_changed(old["isStreaming"] == true, host["isStreaming"] == true)
    |> status_event()
  end

  defp on_frame(%{"t" => "ui-request", "request" => request}, s) do
    case Translate.question(request) do
      nil -> s
      q -> %{s | questions: Enum.take(s.questions ++ [q], @max_questions)} |> status_event()
    end
  end

  defp on_frame(%{"t" => "ui-request-end", "reqId" => id}, s),
    do: s |> drop_question(id) |> status_event()

  defp on_frame(%{"t" => "bye"} = f, s), do: finish(s, "host: " <> Translate.reason(f["reason"]))

  defp on_frame(%{"t" => "error"} = f, %{welcomed: false} = s),
    do: finish(s, "host: " <> Translate.reason(f["message"]))

  defp on_frame(%{"t" => "error"} = f, s),
    do: add_notice(s, "error", "host: " <> Translate.reason(f["message"]))

  # agents, bus, transcript (subagents) and frames from newer hosts
  defp on_frame(_frame, s), do: s

  # The fields of the host's state Portal reads, checked.
  defp host_state(%{} = raw) do
    %{
      "isStreaming" => raw["isStreaming"] == true,
      "queuedMessageCount" => Translate.queued(raw["queuedMessageCount"]),
      "sessionName" => Translate.label(raw["sessionName"]),
      "cwd" => Translate.label(raw["cwd"]),
      "model" => if(is_map(raw["model"]), do: Translate.model(raw["model"])),
      "participants" => if(is_list(raw["participants"]), do: length(raw["participants"]), else: 0)
    }
  end

  defp host_state(_raw), do: host_state(%{})

  defp model_changed(s, false), do: s
  defp model_changed(s, true), do: emit(s, %{type: :model_change, model: model(s)})

  defp queue_changed(s, false), do: s

  defp queue_changed(s, true) do
    n = s.host["queuedMessageCount"]
    emit(s, %{type: :queue, steering: List.duplicate("", n), follow_up: []})
  end

  defp streaming_changed(s, false, true), do: emit(s, %{type: :agent_start})

  defp streaming_changed(s, true, false),
    do: s |> end_stream() |> emit(%{type: :agent_end, reason: :done})

  defp streaming_changed(s, _was, _now), do: s

  # ── host agent events ──

  defp on_event(%{"type" => type, "message" => %{"role" => "assistant"} = m}, s)
       when type in ["message_start", "message_update"] do
    s =
      if s.stream,
        do: s,
        else: emit(%{s | stream: ""}, %{type: :message_start, entry: empty_assistant()})

    {delta, text} = Translate.delta(s.stream, Translate.stream_text(m))
    s = %{s | stream: text}
    if delta == "", do: s, else: emit(s, %{type: :message_update, kind: :text, delta: delta})
  end

  defp on_event(%{"type" => "agent_start"}, s),
    do: s |> put_streaming(true) |> emit(%{type: :agent_start})

  defp on_event(%{"type" => "agent_end"}, s),
    do: s |> end_stream() |> put_streaming(false) |> emit(%{type: :agent_end, reason: :done})

  defp on_event(event, s) do
    s = Enum.reduce(Translate.event(event), s, &emit(&2, &1))

    case Translate.event_notice(event) do
      {level, text} -> add_notice(s, level, text)
      nil -> s
    end
  end

  defp empty_assistant,
    do: %{"type" => "message", "message" => %{"role" => "assistant", "content" => []}}

  defp put_streaming(s, on), do: %{s | host: Map.put(s.host, "isStreaming", on)}

  # ── the transcript ──

  # An entry to show now, or once the reply streaming ends.
  defp show(%{stream: nil} = s, e), do: append(s, e)
  defp show(s, e), do: %{s | held: Enum.take([e | s.held], @max_held)}

  defp append(s, e) do
    entries = [e | s.entries]
    # Trimmed in steps, not on every entry.
    entries =
      if length_over?(entries, @max_entries),
        do: Enum.take(entries, div(@max_entries * 4, 5)),
        else: entries

    emit(%{s | entries: entries}, %{type: :message_end, entry: e})
  end

  defp length_over?(list, n), do: Enum.count_until(list, n + 1) > n

  # The stream is over (its entry arrived, the run ended or was cut off):
  # show what was held behind it, in order.
  defp end_stream(s) do
    held = Enum.reverse(s.held)
    Enum.reduce(held, %{s | stream: nil, held: []}, &append(&2, &1))
  end

  defp add_notice(s, level, text), do: show(s, Translate.notice(level, text))

  # ── helpers ──

  defp writable(%{read_only: true}), do: {:error, :read_only}
  defp writable(%{phase: :live}), do: :ok
  defp writable(_s), do: {:error, :not_connected}

  defp send_frame(%{socket: nil}, _frame), do: {:error, :not_connected}

  defp send_frame(s, frame) do
    s.socket_mod.send_frame(s.socket, frame)
    :ok
  end

  defp finish(%{phase: :ended} = s, _reason), do: s

  defp finish(s, reason) do
    if s.socket, do: s.socket_mod.close(s.socket)
    s = %{s | socket: nil}
    was_running = status(s) == :running

    s =
      %{s | phase: :ended, reason: reason, pending: nil, questions: []}
      |> end_stream()
      |> cancel_timer()

    s = if was_running, do: emit(s, %{type: :agent_end, reason: :stopped}), else: s
    s |> add_notice("info", "remote session ended: #{reason}") |> status_event()
  end

  defp resync(s), do: s |> emit(%{type: :remote_resync}) |> status_event()

  defp status_event(s), do: emit(s, %{type: :remote_status, remote: info_of(s)})

  defp emit(s, event) do
    seq = s.seq + 1
    for pid <- Map.keys(s.subs), do: send(pid, {:collab, s.room, Map.put(event, :seq, seq)})
    %{s | seq: seq}
  end

  defp status(%{phase: :ended}), do: :idle
  defp status(s), do: if(s.host["isStreaming"] == true, do: :running, else: :idle)

  defp model(s), do: s.host["model"] || "remote"

  defp info_of(s) do
    %{
      room: s.link.room_id,
      relay: Link.relay_host(s.link),
      title: s.title,
      cwd: s.cwd,
      phase: s.phase,
      read_only: s.read_only,
      reason: s.reason,
      participants: s.host["participants"] || 0,
      questions: s.questions
    }
  end

  defp assistant?(%{"type" => "message", "message" => %{"role" => "assistant"}}), do: true
  defp assistant?(_), do: false

  defp drop_question(s, id), do: %{s | questions: Enum.reject(s.questions, &(&1["reqId"] == id))}

  defp drop_sub(s, pid) do
    {ref, subs} = Map.pop(s.subs, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    s = %{s | subs: subs}
    if map_size(subs) == 0, do: arm_idle(s), else: s
  end

  defp arm_idle(s) do
    s = cancel_idle(s)
    %{s | idle: Process.send_after(self(), :idle_stop, s.timeouts.idle)}
  end

  defp cancel_idle(%{idle: ref} = s) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{s | idle: nil}
  end

  defp cancel_idle(s), do: s

  # One timer at a time (the welcome, then the snapshot's progress): arming
  # one cancels the other.
  defp arm(s, which) do
    s = cancel_timer(s)
    ref = make_ref()
    tref = Process.send_after(self(), {:timeout, which, ref}, Map.fetch!(s.timeouts, which))
    %{s | timer: {which, tref, ref}}
  end

  defp cancel_timer(%{timer: {_which, tref, _ref}} = s) do
    Process.cancel_timer(tref)
    %{s | timer: nil}
  end

  defp cancel_timer(s), do: s

  # The menu lists remote sessions from the store; keep its labels current.
  # A session joined without a machine keeps the one it was tagged with.
  defp remember(s) do
    fields =
      %{
        "link" => Link.format(s.link),
        "title" => s.title,
        "cwd" => s.cwd,
        "relay" => Link.relay_host(s.link)
      }
      |> Map.merge(machine_fields(s.machine))

    case Store.put(s.link.room_id, fields) do
      :ok ->
        :ok

      other ->
        Logger.warning("[collab] couldn't save the remote session: #{inspect(other)}")
    end
  end

  defp machine_fields(%{room: room, name: name} = m) do
    fields = %{"machine_room" => room, "machine" => name}
    if is_binary(m[:sid]), do: Map.put(fields, "sid", m.sid), else: fields
  end

  defp machine_fields(nil), do: %{}
end
