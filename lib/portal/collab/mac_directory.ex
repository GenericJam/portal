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
    * `{:mac_directory, room, {:offline, reason}}`: the connection dropped.

  The socket (`Portal.Collab.Socket`) reconnects on its own after a drop.
  When it stops for good (the room doesn't exist while the Mac's
  `mix portal.host` isn't running), a new one is tried every
  #{div(10_000, 1000)} s (`:retry`, in ms) while the subscriber lives.
  """

  use GenServer

  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Socket

  @supervisor Portal.Collab.MacDirectories
  @retry 10_000
  # A Mac that sends lists without end can't take the app's memory.
  @max_heap_words 8_000_000

  @doc """
  Starts the directory client for the paired Mac `pairing` (its room `link`
  and `public_key`), telling `subscriber`. Options: `:retry` (ms between new
  sockets after one stopped for good).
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
  Asks the Mac to start its stopped session `sid` (one of the listing's
  `stopped`). The answer is the Mac's next list: the session `starting`,
  then shared, or with an `error`. Dropped while the Mac is offline.
  """
  @spec resume(pid(), String.t()) :: :ok
  def resume(pid, sid) when is_binary(sid),
    do: GenServer.cast(pid, {:send, Directory.resume_frame(sid)})

  @doc """
  Asks the Mac to start a new omp session under the id `sid` (a lowercase
  UUID made on the phone) in `cwd` (one of the listing's `folders`), with
  `text` as its first message (`""` for none). The answer is the Mac's next
  list: the session in `new`, `starting` or with an `error`, then in
  `sessions` with that `sid`. Dropped while the Mac is offline.
  """
  @spec new_session(pid(), String.t(), String.t(), String.t()) :: :ok
  def new_session(pid, sid, cwd, text) when is_binary(sid) and is_binary(cwd) and is_binary(text),
    do: GenServer.cast(pid, {:send, Directory.new_frame(sid, cwd, text)})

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
  def init({%{link: link, public_key: public_key}, subscriber, opts}) do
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
      sub: subscriber,
      sub_ref: Process.monitor(subscriber),
      retry: Keyword.get(opts, :retry, @retry),
      socket: nil,
      # The socket said it stopped for good (a final close).
      closed: false,
      # The time (`at`) of the last list taken: an older one is a replay.
      at: nil,
      timer: nil,
      # The `push` frame, sent on every connect once the phone has a token,
      # and whether the socket is open now (`open`).
      push: nil,
      open: false
    }

    {:ok, connect(s)}
  end

  # The room key stays out of crash reports.
  @impl true
  def format_status(status),
    do: Map.update(status, :state, nil, &%{&1 | link: :redacted, push: :redacted})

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

  def handle_info({:collab_socket, _old, _msg}, s), do: {:noreply, s}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{sub_ref: ref} = s),
    do: {:stop, :normal, s}

  # The socket stopped for good: a new one later. A socket that died without
  # saying why (its heap limit, a crash) leaves the list stale: offline too.
  def handle_info({:EXIT, socket, _reason}, %{socket: socket} = s) do
    unless s.closed, do: tell(s, {:offline, "the connection to the Mac stopped"})
    s = %{s | socket: nil, open: false}
    {:noreply, %{s | timer: Process.send_after(self(), :reconnect, s.retry)}}
  end

  def handle_info({:EXIT, _pid, _reason}, s), do: {:noreply, s}

  def handle_info(:reconnect, %{socket: nil} = s), do: {:noreply, connect(%{s | timer: nil})}
  def handle_info(:reconnect, s), do: {:noreply, s}

  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    if s.socket, do: Socket.close(s.socket)
    :ok
  end

  defp connect(s) do
    {:ok, socket} =
      Socket.start_link(s.link.ws_url, s.link.key, self(),
        final: %{4004 => "the Mac isn't sharing its sessions now"}
      )

    %{s | socket: socket, closed: false, open: false}
  end

  defp on_socket(:open, s) do
    Socket.send_frame(s.socket, Directory.list_frame())
    if s.push, do: Socket.send_frame(s.socket, s.push)
    %{s | open: true}
  end

  defp on_socket({:frame, frame}, s) do
    case Directory.parse_sessions(frame, s.public_key, s.link.room_id) do
      {:ok, %{at: at} = listing} when s.at == nil or at >= s.at ->
        tell(s, {:ok, listing})
        %{s | at: at}

      _ ->
        s
    end
  end

  defp on_socket({:closed, reason, retrying?}, s) do
    tell(s, {:offline, reason})
    %{s | closed: not retrying?, open: false}
  end

  defp on_socket(_other, s), do: s

  defp tell(s, msg), do: send(s.sub, {:mac_directory, s.link.room_id, msg})
end
