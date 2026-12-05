defmodule Portal.Collab.MacDirectory do
  @moduledoc """
  The phone's side of a paired Mac's directory (`Portal.Collab.Directory`):
  a guest in the Mac's directory room that asks for the list of its shared
  omp sessions and passes each answer on, and asks the Mac to start a saved
  session (`resume/2`) or a new one (`new_session/4`). It gives the Mac
  the phone's push token (`push_token/3`) on every connect once it has one.

  One runs per Mac for a subscriber (the menu's sessions page), under
  `Portal.Collab.MacDirectories`, and stops when that subscriber goes or on
  `stop/1`. The subscriber gets, tagged with the directory room id:

    * `{:mac_directory, room, {:ok, listing}}`: the Mac's list
      (`Portal.Collab.Directory.parse_sessions/3`: only lists the Mac's key
      signed for this room, none older than the last one taken), after every
      (re)connect and whenever the Mac's sessions change;
    * `{:mac_directory, room, {:offline, reason}}`: the connection dropped;
    * `{:mac_directory, room, {:relay, host, fallback?}}`: it moved to
      another relay, `host` its name and `fallback?` false for the main one.

  The socket (`Portal.Collab.Socket`) reconnects on its own after a drop.
  When it stops for good (the room doesn't exist while the Mac's
  `mix portal.host` isn't running), a new one is tried every
  #{div(10_000, 1000)} s (`:retry`, in ms) while the subscriber lives.

  ## Fallback relays

  A pairing may name fallback relays: the same room and key on other
  relays, which the Mac hosts too. The client starts on the main relay. It
  moves to the next relay (after the last, back to the main one) when the
  one it is on gives no list within #{div(10_000, 1000)} s (`:switch_ms`)
  of a connect or a drop, or after 3 drops or refusals without a list
  in between. While on a fallback it tries the main relay every
  #{div(300_000, 60_000)} minutes (`:probe_ms`) with a second socket, which
  asks for the list. When the Mac's list comes back on it, that socket
  takes over and the fallback's closes. The push token goes once on the
  new socket, as on any connect. Without fallbacks it never moves.
  """

  use GenServer

  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Socket

  @supervisor Portal.Collab.MacDirectories
  @retry 10_000
  @switch_ms 10_000
  @max_failures 3
  @probe_ms 300_000
  @final %{4004 => "the computer isn't sharing its sessions now"}
  # A Mac that sends lists without end can't take the app's memory.
  @max_heap_words 8_000_000

  @doc """
  Starts the directory client for the paired Mac `pairing` (its room `link`,
  `public_key` and `fallbacks`), telling `subscriber`. Options: `:retry`
  (ms between new sockets after one stopped for good), `:switch_ms` (how
  long a relay may go without a list before the next one is tried) and
  `:probe_ms` (how often the main relay is tried while on a fallback).
  """
  @spec start(Directory.pairing(), pid(), keyword()) :: DynamicSupervisor.on_start_child()
  def start(%{link: %Link{}, public_key: <<_::256>>} = pairing, subscriber, opts \\ [])
      when is_pid(subscriber),
      do: DynamicSupervisor.start_child(@supervisor, {__MODULE__, {pairing, subscriber, opts}})

  @doc false
  def start_link({pairing, subscriber, opts}),
    do: GenServer.start_link(__MODULE__, {pairing, subscriber, opts})

  @doc false
  def child_spec(arg),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, restart: :temporary}

  @doc "Stops the client and closes its socket. `:ok` when it is already gone."
  @spec stop(pid()) :: :ok
  def stop(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _ -> :ok
  end

  @doc """
  The host of the relay the client is on now (`my.omp.sh`), and whether it
  is a fallback.
  """
  @spec relay(pid()) :: {String.t(), boolean()}
  def relay(pid), do: GenServer.call(pid, :relay)

  @doc """
  Asks the Mac to start its stopped session `sid` (one of the listing's
  `stopped`). The answer is the Mac's next list: the session `starting`,
  then shared, or with an `error`. Dropped while the Mac is offline.
  """
  @spec resume(pid(), String.t()) :: :ok
  def resume(pid, sid) when is_binary(sid),
    do: GenServer.cast(pid, {:send, Directory.resume_frame(sid)})

  @doc """
  Asks the Mac to start a new `agent` session (one of the listing's
  `agents`) under the id `sid` (a lowercase UUID made on the phone) in
  `cwd` (one of the listing's `folders`), with `text` as its first message
  (`""` for none). The answer is the Mac's next list: the session in
  `new`, `starting` or with an `error`, then in `sessions` with that `sid`.
  Dropped while the Mac is offline.
  """
  @spec new_session(pid(), String.t(), String.t(), String.t(), Directory.agent()) :: :ok
  def new_session(pid, sid, cwd, text, agent)
      when is_binary(sid) and is_binary(cwd) and is_binary(text) and is_binary(agent),
      do: GenServer.cast(pid, {:send, Directory.new_frame(sid, cwd, text, agent)})

  @doc """
  Gives the Mac the phone's push token for `platform` (`:android` or
  `:ios`), now when connected and again after every reconnect, so the Mac
  can notify the phone while Portal is closed. The token stays out of logs.
  """
  @spec push_token(pid(), Directory.platform(), String.t()) :: :ok
  def push_token(pid, platform, token) when platform in [:android, :ios] and is_binary(token),
    do: GenServer.cast(pid, {:push_token, Directory.push_frame(platform, token)})

  # ── GenServer ──

  @impl true
  def init({%{link: link, public_key: public_key} = pairing, subscriber, opts}) do
    Process.flag(:trap_exit, true)

    Process.flag(:max_heap_size, %{
      size: @max_heap_words,
      kill: true,
      error_logger: true,
      include_shared_binaries: true
    })

    s = %{
      link: link,
      public_key: public_key,
      # The main relay's room first, then the fallbacks'.
      relays: [
        link.ws_url | Enum.map(Map.get(pairing, :fallbacks, []), &"#{&1}/r/#{link.room_id}")
      ],
      on: 0,
      sub: subscriber,
      sub_ref: Process.monitor(subscriber),
      retry: Keyword.get(opts, :retry, @retry),
      switch_ms: Keyword.get(opts, :switch_ms, @switch_ms),
      probe_ms: Keyword.get(opts, :probe_ms, @probe_ms),
      socket: nil,
      # The socket said it stopped for good (a final close).
      closed: false,
      # The time (`at`) of the last list taken: an older one is a replay.
      at: nil,
      timer: nil,
      # Drops on this relay since its last list, and the timer that moves
      # to the next relay when no list comes.
      failures: 0,
      switch: nil,
      # The socket that tries the main relay while on a fallback, and the
      # timer that starts the next try or ends this one.
      probe: nil,
      probe_timer: nil,
      # The `push` frame, sent on every connect once the phone has a token,
      # and whether the socket is open now (`open`).
      push: nil,
      open: false
    }

    {:ok, connect(s)}
  end

  # The room key and the room ids stay out of crash reports.
  @impl true
  def format_status(status),
    do:
      Map.update(
        status,
        :state,
        nil,
        &%{&1 | link: :redacted, push: :redacted, relays: :redacted}
      )

  @impl true
  def handle_call(:relay, _from, s), do: {:reply, {host(s, s.on), s.on != 0}, s}

  @impl true
  def handle_cast({:push_token, frame}, s) do
    if s.open, do: Socket.send_frame(s.socket, frame)
    {:noreply, %{s | push: frame}}
  end

  def handle_cast({:send, frame}, %{socket: socket} = s) when socket != nil do
    Socket.send_frame(socket, frame)
    {:noreply, s}
  end

  def handle_cast({:send, _frame}, s), do: {:noreply, s}

  @impl true
  def handle_info({:collab_socket, socket, msg}, %{socket: socket} = s),
    do: {:noreply, on_socket(msg, s)}

  def handle_info({:collab_socket, probe, msg}, %{probe: probe} = s),
    do: {:noreply, on_probe(msg, s)}

  def handle_info({:collab_socket, _old, _msg}, s), do: {:noreply, s}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{sub_ref: ref} = s),
    do: {:stop, :normal, s}

  # The socket stopped for good: a new one later. A socket that died without
  # saying why (its heap limit, a crash) leaves the list stale: offline too.
  def handle_info({:EXIT, socket, _reason}, %{socket: socket} = s) do
    s = %{s | socket: nil, open: false}

    s =
      if s.closed,
        do: s,
        else: failed(tap(s, &tell(&1, {:offline, "the connection to the computer stopped"})))

    # A failure may have moved it to another relay already.
    if s.socket,
      do: {:noreply, s},
      else: {:noreply, %{s | timer: Process.send_after(self(), :reconnect, s.retry)}}
  end

  def handle_info({:EXIT, probe, _reason}, %{probe: probe} = s), do: {:noreply, probe_failed(s)}
  def handle_info({:EXIT, _pid, _reason}, s), do: {:noreply, s}

  def handle_info(:reconnect, %{socket: nil} = s), do: {:noreply, connect(%{s | timer: nil})}
  def handle_info(:reconnect, s), do: {:noreply, s}

  def handle_info({:switch, ref}, %{switch: {_tref, ref}} = s),
    do: {:noreply, switch(%{s | switch: nil}, next(s))}

  # A stale tick (it moved back, or a probe runs) starts nothing.
  def handle_info(:probe, %{probe: nil, on: on} = s) when on != 0 do
    {:ok, probe} = Socket.start_link(hd(s.relays), s.link.key, self(), final: @final)
    timer = Process.send_after(self(), {:probe_timeout, probe}, s.switch_ms)
    {:noreply, %{s | probe: probe, probe_timer: timer}}
  end

  def handle_info({:probe_timeout, probe}, %{probe: probe} = s), do: {:noreply, probe_failed(s)}

  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    if s.socket, do: Socket.close(s.socket)
    if s.probe, do: Socket.close(s.probe)
    :ok
  end

  defp connect(s) do
    {:ok, socket} = Socket.start_link(Enum.at(s.relays, s.on), s.link.key, self(), final: @final)
    arm_switch(%{s | socket: socket, closed: false, open: false})
  end

  defp on_socket(:open, s) do
    Socket.send_frame(s.socket, Directory.list_frame())
    if s.push, do: Socket.send_frame(s.socket, s.push)
    %{s | open: true}
  end

  defp on_socket({:frame, frame}, s) do
    case listing(s, frame) do
      {:ok, listing} -> s |> proven() |> take(listing)
      :error -> s
    end
  end

  defp on_socket({:closed, reason, retrying?}, s) do
    tell(s, {:offline, reason})
    failed(%{s | closed: not retrying?, open: false})
  end

  defp on_socket(_other, s), do: s

  defp listing(s, frame) do
    case Directory.parse_sessions(frame, s.public_key, s.link.room_id) do
      {:ok, %{at: at} = listing} when s.at == nil or at >= s.at -> {:ok, listing}
      _ -> :error
    end
  end

  defp take(s, listing) do
    tell(s, {:ok, listing})
    %{s | at: listing.at}
  end

  # ── relays ──

  # A list came on this relay: it works.
  defp proven(s), do: cancel_switch(%{s | failures: 0})

  # A drop or a refusal: the next relay after #{@max_failures}, or once no
  # list came in time.
  defp failed(%{relays: [_only]} = s), do: s

  defp failed(s) do
    s = %{s | failures: s.failures + 1}
    if s.failures >= @max_failures, do: switch(s, next(s)), else: arm_switch(s)
  end

  defp next(s), do: rem(s.on + 1, length(s.relays))

  defp switch(s, on) do
    if s.socket, do: Socket.close(s.socket)
    if s.timer, do: Process.cancel_timer(s.timer)
    s = %{cancel_switch(s) | on: on, failures: 0, socket: nil, timer: nil}
    s = if on == 0, do: stop_probe(s), else: schedule_probe(s)
    tell(s, {:relay, host(s, on), on != 0})
    connect(s)
  end

  defp arm_switch(%{relays: [_only]} = s), do: s
  defp arm_switch(%{switch: {_tref, _ref}} = s), do: s

  defp arm_switch(s) do
    ref = make_ref()
    %{s | switch: {Process.send_after(self(), {:switch, ref}, s.switch_ms), ref}}
  end

  defp cancel_switch(%{switch: {tref, _ref}} = s) do
    Process.cancel_timer(tref)
    %{s | switch: nil}
  end

  defp cancel_switch(s), do: s

  # The probe asked for the list on the main relay: a list there moves the
  # client back, with the probe as its socket.
  defp on_probe(:open, s) do
    Socket.send_frame(s.probe, Directory.list_frame())
    s
  end

  defp on_probe({:frame, frame}, s) do
    case listing(s, frame) do
      {:ok, listing} -> s |> back_to_main() |> take(listing)
      :error -> s
    end
  end

  defp on_probe({:closed, _reason, _retrying?}, s), do: probe_failed(s)
  defp on_probe(_other, s), do: s

  defp back_to_main(s) do
    Process.cancel_timer(s.probe_timer)
    if s.socket, do: Socket.close(s.socket)
    if s.timer, do: Process.cancel_timer(s.timer)
    if s.push, do: Socket.send_frame(s.probe, s.push)

    s = %{
      cancel_switch(s)
      | socket: s.probe,
        probe: nil,
        probe_timer: nil,
        on: 0,
        failures: 0,
        timer: nil,
        open: true,
        closed: false
    }

    tell(s, {:relay, host(s, 0), false})
    s
  end

  defp probe_failed(s) do
    Socket.close(s.probe)
    Process.cancel_timer(s.probe_timer)
    schedule_probe(%{s | probe: nil, probe_timer: nil})
  end

  defp schedule_probe(%{probe: nil, probe_timer: nil} = s),
    do: %{s | probe_timer: Process.send_after(self(), :probe, s.probe_ms)}

  defp schedule_probe(s), do: s

  defp stop_probe(s) do
    if s.probe, do: Socket.close(s.probe)
    if s.probe_timer, do: Process.cancel_timer(s.probe_timer)
    %{s | probe: nil, probe_timer: nil}
  end

  defp host(s, on), do: URI.parse(Enum.at(s.relays, on)).host

  defp tell(s, msg), do: send(s.sub, {:mac_directory, s.link.room_id, msg})
end
