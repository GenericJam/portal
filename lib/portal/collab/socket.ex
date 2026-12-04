defmodule Portal.Collab.Socket do
  @moduledoc """
  The WebSocket to an omp Collab relay (a mirror of omp's
  `packages/collab-web/src/lib/socket.ts`). A guest by default, or the host
  of the room with `role: :host` (the Mac directory, `Mix.Portal.Host`).

  Started and linked by its owner (`Portal.Collab.Session`,
  `Mix.Portal.Host`), which gets:

    * `{:collab_socket, pid, :open}` after every (re)connect: send `hello`;
    * `{:collab_socket, pid, {:frame, frame}}`: a decrypted host frame, a
      string-keyed map; a host gets `{:frame, frame, peer}`, with the
      relay's id of the guest that sent it;
    * `{:collab_socket, pid, {:control, msg}}`: a relay control message;
    * `{:collab_socket, pid, {:closed, reason, retrying?}}`: the connection
      dropped. When `retrying?` is false the socket has stopped for good.

  Reconnects with exponential backoff (1 s doubling to 30 s, ±25 % jitter).
  Relay close codes 4004 (no such room), 4009 and 4029 are final for a
  guest. A guest also stops on a frame that doesn't decrypt (wrong key or
  tampering), and retries 4001 (room closed): a host whose relay connection
  dropped recreates the room. A host drops a guest frame that doesn't
  decrypt, and retries 4009 (another host holds the room) with growing
  waits: that may be its own earlier connection the relay hasn't dropped
  yet, or someone squatting the room.

  TLS verifies the relay's certificate against the CA store
  (`Portal.Certs` loads castore's bundle on the phone).
  """

  use WebSockex

  alias Portal.Collab.Wire

  @backoff_base 1_000
  @backoff_max 30_000
  @ping_every 25_000
  # A frame the relay streams without end can't take the app's memory: past
  # 128 MB this process is killed, and the session ends with a reason.
  @max_heap_words 16_000_000

  @final %{
    4004 => "the room doesn't exist (the session may have ended)",
    4009 => "a host is already connected to this room",
    4029 => "the room is full"
  }

  @host_final Map.delete(@final, 4009)

  @doc """
  Starts the socket for `ws_url` (`wss://host/r/<room>`, no query) with the
  room `key`. Returns at once; the connection is made in the background.

  Options: `role:` `:guest` (the default) or `:host`; `final:` sentences
  for final close codes, over the defaults (`%{4004 => "…"}`), for owners
  whose room isn't an omp session's.
  """
  @spec start_link(String.t(), binary(), pid(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start_link(ws_url, key, owner \\ self(), opts \\ []) do
    role = Keyword.get(opts, :role, :guest)
    url = ws_url <> "?role=" <> Atom.to_string(role)
    defaults = if role == :host, do: @host_final, else: @final

    state = %{
      owner: owner,
      key: key,
      url: url,
      role: role,
      final: Map.merge(defaults, Keyword.get(opts, :final, %{})),
      attempt: 0,
      retry_missing: false,
      ping: nil
    }

    WebSockex.start_link(
      url,
      __MODULE__,
      state,
      [async: true, handle_initial_conn_failure: true] ++ conn_opts(URI.parse(url))
    )
  end

  @doc "Seals and sends a frame (a JSON-encodable map). A host's goes to every guest."
  @spec send_frame(pid(), map()) :: :ok
  def send_frame(socket, frame), do: WebSockex.cast(socket, {:send, frame})

  @doc """
  Closes the connection on purpose; no reconnect. An exit, not a message:
  WebSockex doesn't read its mailbox while it waits to reconnect, so a
  message could wait forever.
  """
  @spec close(pid()) :: true
  def close(socket) do
    # Unlinked first: the exit must not come back to the caller (a mix task
    # that doesn't trap exits would die of it).
    Process.unlink(socket)
    Process.exit(socket, :shutdown)
  end

  # Read at every connect: the CA store may change after start (the phone
  # loads castore's bundle at boot, `Portal.Certs`).
  defp conn_opts(%URI{scheme: "wss", host: host}) do
    [
      socket_connect_timeout: 15_000,
      insecure: false,
      ssl_options: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        server_name_indication: String.to_charlist(host),
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  defp conn_opts(_uri), do: [socket_connect_timeout: 15_000]

  @impl true
  def handle_connect(_conn, state) do
    Process.flag(:max_heap_size, %{
      size: @max_heap_words,
      kill: true,
      error_logger: true,
      include_shared_binaries: true
    })

    tell(state, :open)
    # While waiting for the host to reopen its room, the relay accepts every
    # connection and then refuses the room: keep backing off until a frame
    # proves the room is there (as omp's web client does).
    attempt = if state.retry_missing, do: state.attempt, else: 0
    {:ok, %{state | attempt: attempt} |> schedule_ping()}
  end

  # The room key stays out of crash reports and `:sys.get_status/1`.
  @impl true
  def format_status(_opt, [_pdict, state]), do: [data: [{~c"State", %{state | key: :redacted}}]]

  @impl true
  def handle_frame({:binary, data}, state) do
    case Wire.decode(data, state.key) do
      {:ok, peer, frame} ->
        tell(state, if(state.role == :host, do: {:frame, frame, peer}, else: {:frame, frame}))
        {:ok, %{state | retry_missing: false, attempt: 0}}

      {:error, :bad_key} when state.role == :guest ->
        tell(state, {:closed, "the link's key doesn't open this room's messages", false})
        {:close, %{state | owner: nil}}

      {:error, _} ->
        {:ok, state}
    end
  end

  def handle_frame({:text, text}, state) do
    with {:ok, msg} <- Wire.control(text), do: tell(state, {:control, msg})
    {:ok, state}
  end

  def handle_frame(_frame, state), do: {:ok, state}

  @impl true
  def handle_cast({:send, frame}, state),
    do: {:reply, {:binary, Wire.encode(frame, state.key)}, state}

  def handle_cast(_msg, state), do: {:ok, state}

  @impl true
  def handle_info(:ping, state), do: {:reply, :ping, schedule_ping(state)}
  def handle_info(_msg, state), do: {:ok, state}

  @impl true
  def handle_disconnect(_status, %{owner: nil} = state), do: {:ok, state}

  def handle_disconnect(%{reason: reason}, state) do
    state = cancel_ping(state)

    case reason do
      {:remote, 4001, _} when state.role == :guest ->
        retry(%{state | retry_missing: true}, "the host closed the room")

      {:remote, 4004, _} when state.role == :guest and state.retry_missing ->
        retry(state, "waiting for the host to reopen the room")

      # The relay accepts each try, then refuses: keep the backoff growing.
      {:remote, 4009, _} when state.role == :host ->
        retry(%{state | retry_missing: true}, "another host holds the room, trying again")

      {:remote, code, _} when is_map_key(state.final, code) ->
        tell(state, {:closed, state.final[code], false})
        {:ok, state}

      other ->
        retry(state, describe(other))
    end
  end

  defp retry(state, reason) do
    tell(state, {:closed, reason, true})
    base = min(@backoff_base * Integer.pow(2, state.attempt), @backoff_max)
    Process.sleep(round(base * (0.75 + :rand.uniform() * 0.5)))
    uri = URI.parse(state.url)
    {:reconnect, WebSockex.Conn.new(uri, conn_opts(uri)), %{state | attempt: state.attempt + 1}}
  end

  defp describe({:remote, :normal}), do: "the relay closed the connection"
  defp describe({:remote, code, ""}), do: "connection lost (code #{code})"
  defp describe({:remote, code, msg}), do: "connection lost (#{code}: #{msg})"
  defp describe(%{__exception__: true} = e), do: "can't reach the relay: " <> Exception.message(e)
  defp describe(:normal), do: "connection lost"
  defp describe(other), do: "connection lost: #{inspect(other)}"

  defp schedule_ping(state) do
    state = cancel_ping(state)
    %{state | ping: Process.send_after(self(), :ping, @ping_every)}
  end

  defp cancel_ping(%{ping: nil} = state), do: state

  defp cancel_ping(%{ping: ref} = state) do
    Process.cancel_timer(ref)
    %{state | ping: nil}
  end

  defp tell(%{owner: nil}, _msg), do: :ok
  defp tell(%{owner: owner}, msg), do: send(owner, {:collab_socket, self(), msg})
end
