defmodule Portal.Machines do
  @moduledoc """
  Every machine this phone is paired with, connected at once: one
  `Portal.Collab.MacDirectory` per paired machine (`Portal.Collab.Macs`),
  each machine's latest listing and whether it is online.

  A screen `subscribe/1`s (it gets the snapshot back) and then gets
  `{:machines, snapshot}` after every change, until it exits. A snapshot
  is the machines sorted by name, each `t:machine/0`.

  `resume/2` and `new_session/3` ask a machine to start a session. The
  caller is the session's owner: when the session shows up live in that
  machine's listing (by its omp `sid`), the owner gets
  `{:machines_live, room, sid, session}` once (`session` a listing entry,
  with its `link`), and joins it. An owner that exits drops its requests.

  A directory client that crashes is started again after `:retry` ms
  (the machine shows offline meanwhile).

  A machine reached through one of its fallback relays
  (`Portal.Collab.MacDirectory`) names that relay's host in `via`, `nil`
  on its main relay.

  It also runs the phone's notifications (`Portal.Notifications`). It asks
  for the permission once, when a machine is paired or a screen calls
  `prompt_notifications/0` while one is, and registers for push once it is
  granted. The push token goes to every machine's directory client, which
  sends it to the machine on every (re)connect. A notice in a machine's
  listing that this phone hasn't seen shows as a local notification, unless
  the machine pushes to this phone itself. The notices in a machine's first
  listing after the start are old and don't show. A tapped notification
  (`open_notice/1`) joins its session and sends the screen showing
  `{:open_route, route}`, the route for `Portal.ScreenParts.home/2`: the
  machine's sessions, and the session on top when it is live.
  """

  use GenServer

  require Logger

  alias Portal.Collab.Directory
  alias Portal.Collab.MacDirectory
  alias Portal.Collab.Macs
  alias Portal.Notifications

  @retry 5_000

  @type state :: :connecting | :online | :offline

  @type machine :: %{
          room: String.t(),
          name: String.t(),
          state: state(),
          reason: String.t() | nil,
          error: String.t() | nil,
          sessions: [Directory.session()],
          stopped: [Directory.stopped()],
          folders: [%{path: String.t(), used: integer() | nil}],
          new: [Directory.new()],
          agents: [Directory.agent()],
          seen: integer() | nil,
          via: String.t() | nil
        }

  # ── API ──

  @doc """
  Starts the process, registered as `#{inspect(__MODULE__)}` (`Portal.App`,
  after `Portal.Collab`). Options: `:retry` (ms before a crashed directory
  client is started again), `:directory` (options for
  `Portal.Collab.MacDirectory.start/3`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sends `pid` `{:machines, snapshot}` after every change. Returns the snapshot now."
  @spec subscribe(pid()) :: [machine()]
  def subscribe(pid \\ self()), do: GenServer.call(__MODULE__, {:subscribe, pid})

  @doc "The machines now, sorted by name."
  @spec snapshot() :: [machine()]
  def snapshot, do: GenServer.call(__MODULE__, :snapshot)

  @doc "One machine by its directory room id, or `nil`."
  @spec get(String.t()) :: machine() | nil
  def get(room), do: Enum.find(snapshot(), &(&1.room == room))

  @doc """
  Pairs with a machine (`Portal.Collab.Directory.from_text/1`) and connects
  to it. Pairing again with the same room replaces it.
  """
  @spec pair(Directory.pairing()) :: :ok | {:error, String.t()}
  def pair(pairing), do: GenServer.call(__MODULE__, {:pair, pairing})

  @doc """
  Forgets the machine: closes its directory, drops the pairing and the links
  of the sessions joined from it (`Portal.Collab.forget/1`).
  """
  @spec forget(String.t()) :: :ok
  def forget(room), do: GenServer.call(__MODULE__, {:forget, room})

  @doc "Asks the machine `room` to start its saved session `sid`. The caller owns it."
  @spec resume(String.t(), String.t()) :: :ok | {:error, String.t()}
  def resume(room, sid), do: GenServer.call(__MODULE__, {:resume, room, sid})

  @doc """
  Asks the machine `room` to start a new `agent` session (one of its
  `agents`) in `cwd`, with `text` as its first message (`""`: none). The
  caller owns it. Returns the new session's id.
  """
  @spec new_session(String.t(), String.t(), String.t(), Directory.agent()) ::
          {:ok, String.t()} | {:error, String.t()}
  def new_session(room, cwd, text, agent)
      when is_binary(cwd) and is_binary(text) and is_binary(agent),
      do: GenServer.call(__MODULE__, {:new, room, cwd, String.trim(text), agent})

  @doc "A new session id: a lowercase UUID v4."
  @spec new_sid() :: String.t()
  def new_sid do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    hex = Base.encode16(<<a::48, 4::4, b::12, 2::2, c::62>>, case: :lower)

    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> = hex
    Enum.join([p1, p2, p3, p4, p5], "-")
  end

  @doc """
  Asks for the notifications permission when a machine is paired and this
  phone hasn't asked before. Called by the machines screen once it shows.
  """
  @spec prompt_notifications() :: :ok
  def prompt_notifications, do: GenServer.cast(__MODULE__, :prompt)

  @doc """
  Opens the session a tapped notification points at (its `data`: `machine`,
  the directory room, and `sid`), through the screen showing.
  """
  @spec open_notice(map()) :: :ok
  def open_notice(data), do: GenServer.cast(__MODULE__, {:open_notice, data})

  # ── GenServer ──

  @impl true
  def init(opts) do
    s = %{
      machines: %{},
      subs: MapSet.new(),
      refs: %{},
      pending: %{},
      retry: Keyword.get(opts, :retry, @retry),
      dir_opts: Keyword.get(opts, :directory, []),
      token: Notifications.load_push(),
      registered: false,
      push_error: false,
      tap: nil
    }

    {:ok, s, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, s) do
    machines =
      Macs.list()
      |> Enum.flat_map(fn %{"room" => room} ->
        case Macs.pairing(room) do
          nil -> []
          pairing -> [{room, connect(new_machine(room, pairing), s)}]
        end
      end)
      |> Map.new()

    s = %{s | machines: machines}

    # Granted on an earlier start (or no prompt on this Android): register
    # again, so the token stays current and taps come here.
    s = if native().notification_status() == :granted, do: register(s), else: s
    {:noreply, s}
  end

  @impl true
  def handle_call({:subscribe, pid}, _from, s) do
    s = s |> watch(pid) |> Map.update!(:subs, &MapSet.put(&1, pid))
    {:reply, snap(s), s}
  end

  def handle_call(:snapshot, _from, s), do: {:reply, snap(s), s}

  def handle_call({:pair, %{link: %{room_id: room}} = pairing}, _from, s) do
    case Macs.put(pairing) do
      :ok ->
        if old = s.machines[room], do: disconnect(old)
        machine = connect(new_machine(room, pairing), s)
        {:reply, :ok, push(prompt(put_in(s.machines[room], machine)))}

      {:error, _} ->
        {:reply, {:error, "Couldn't save the pairing on this phone. Try again."}, s}
    end
  end

  def handle_call({:forget, room}, _from, s) do
    if m = s.machines[room], do: disconnect(m)
    _ = Macs.delete(room)

    for %{"machine_room" => ^room, "room" => session} <- Portal.Collab.list(),
        do: Portal.Collab.forget(session)

    pending = Map.reject(s.pending, fn {{r, _sid}, _owner} -> r == room end)
    {:reply, :ok, push(%{s | machines: Map.delete(s.machines, room), pending: pending})}
  end

  def handle_call({:resume, room, sid}, {owner, _}, s) do
    case reachable(s, room) do
      {:ok, m} ->
        MacDirectory.resume(m.dir, sid)
        {:reply, :ok, await(s, room, sid, owner)}

      {:error, sentence} ->
        {:reply, {:error, sentence}, s}
    end
  end

  def handle_call({:new, room, cwd, text, agent}, {owner, _}, s) do
    case reachable(s, room) do
      {:ok, m} ->
        sid = new_sid()
        :ok = MacDirectory.new_session(m.dir, sid, cwd, text, agent)
        {:reply, {:ok, sid}, await(s, room, sid, owner)}

      {:error, sentence} ->
        {:reply, {:error, sentence}, s}
    end
  end

  @impl true
  def handle_cast(:prompt, s), do: {:noreply, prompt(s)}

  def handle_cast({:open_notice, data}, s), do: {:noreply, open_notice(s, data)}

  @impl true
  def handle_info({:mac_directory, room, msg}, s) do
    case s.machines[room] do
      nil -> {:noreply, s}
      m -> {:noreply, s |> update_machine(m, msg) |> deliver(room) |> resolve_tap(room) |> push()}
    end
  end

  # A directory client died on its own (its heap limit, a crash): offline,
  # and a new one later.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, s) do
    case Enum.find(s.machines, fn {_room, m} -> m.ref == ref end) do
      {room, m} ->
        Process.send_after(self(), {:reconnect, room, ref}, s.retry)

        m = %{
          m
          | dir: nil,
            ref: nil,
            state: :offline,
            reason: "the connection to the machine stopped"
        }

        {:noreply, push(put_in(s.machines[room], m))}

      nil ->
        {:noreply, drop_watcher(s, ref)}
    end
  end

  def handle_info({:reconnect, room, _old_ref}, s) do
    case s.machines[room] do
      %{dir: nil} = m -> {:noreply, push(put_in(s.machines[room], connect(m, s)))}
      _ -> {:noreply, s}
    end
  end

  def handle_info({:permission, :notifications, :granted}, s), do: {:noreply, register(s)}

  def handle_info({:push_token, platform, token}, s)
      when platform in [:android, :ios] and is_binary(token) do
    case %{platform: platform, token: token} do
      same when same == s.token ->
        {:noreply, s}

      new ->
        _ = Notifications.save_push(new)
        for {_room, %{dir: dir}} <- s.machines, dir != nil, do: send_token(dir, new)
        {:noreply, %{s | token: new}}
    end
  end

  # No push on this phone (no Firebase configuration yet, no Google Play
  # services): local notifications still show while the app runs.
  def handle_info({:push_token_error, platform, reason}, %{push_error: false} = s) do
    Logger.info("No push on #{platform}: #{inspect(reason)}. Local notifications still work.")
    {:noreply, %{s | push_error: true}}
  end

  def handle_info({:notification, %{presentation: :tap, data: data}}, s),
    do: {:noreply, open_notice(s, data)}

  def handle_info(_msg, s), do: {:noreply, s}

  # ── helpers ──

  defp new_machine(room, pairing) do
    %{
      room: room,
      name: pairing.name,
      pairing: pairing,
      dir: nil,
      ref: nil,
      state: :connecting,
      reason: nil,
      error: nil,
      sessions: [],
      stopped: [],
      folders: [],
      new: [],
      agents: ["omp"],
      seen: nil,
      via: nil,
      push: [],
      notices: nil
    }
  end

  defp connect(m, s) do
    {:ok, pid} = MacDirectory.start(m.pairing, self(), s.dir_opts)
    if s.token, do: send_token(pid, s.token)
    %{m | dir: pid, ref: Process.monitor(pid), state: :connecting, reason: nil, via: nil}
  end

  defp send_token(dir, %{platform: platform, token: token}),
    do: MacDirectory.push_token(dir, platform, token)

  defp native, do: Portal.Native.impl()

  # Asks once, after a machine is paired, unless it is granted already.
  # The answer comes here: {:permission, :notifications, _}.
  defp prompt(%{registered: true} = s), do: s

  defp prompt(s) do
    cond do
      s.machines == %{} or Notifications.asked?() ->
        s

      native().notification_status() == :granted ->
        register(s)

      true ->
        if native().request_notifications() == :ok, do: _ = Notifications.mark_asked()
        s
    end
  end

  defp register(%{registered: true} = s), do: s

  defp register(s) do
    _ = native().register_push()
    %{s | registered: true}
  end

  defp disconnect(%{dir: nil}), do: :ok

  defp disconnect(%{dir: pid, ref: ref}) do
    Process.demonitor(ref, [:flush])
    MacDirectory.stop(pid)
  end

  defp reachable(s, room) do
    case s.machines[room] do
      nil ->
        {:error, "This phone isn't paired with that machine any more."}

      %{state: :online} = m ->
        {:ok, m}

      %{name: name} ->
        {:error,
         "#{name} is offline. Is its Portal host running? (/portal host install in omp or pi)"}
    end
  end

  defp update_machine(s, m, {:ok, listing}) do
    m = %{
      m
      | state: :online,
        reason: nil,
        error: listing.error,
        sessions: listing.sessions,
        stopped: listing.stopped,
        folders: listing.folders,
        new: listing.new,
        agents: Map.get(listing, :agents, ["omp"]),
        seen: System.os_time(:millisecond),
        push: Map.get(listing, :push, [])
    }

    put_in(s.machines[m.room], notify(s, m, Map.get(listing, :notices, [])))
  end

  defp update_machine(s, m, {:offline, reason}),
    do: put_in(s.machines[m.room], %{m | state: :offline, reason: reason})

  # `via`: the fallback relay's host while the machine is reached there.
  defp update_machine(s, m, {:relay, host, fallback?}),
    do: put_in(s.machines[m.room], %{m | via: if(fallback?, do: host)})

  # The machine's first listing since the start: its notices are old.
  defp notify(_s, %{notices: nil} = m, notices), do: %{m | notices: Notifications.ids(notices)}

  defp notify(s, m, notices) do
    {new, seen} = Notifications.fresh(notices, m.notices)

    if local?(s, m),
      do: Enum.each(new, &native().schedule_notification(Notifications.local(&1, m.room, m.name)))

    %{m | notices: seen}
  end

  # The machine pushes to this phone itself when it can send to its
  # platform and has its token.
  defp local?(%{token: %{platform: platform}}, m), do: platform not in m.push
  defp local?(_s, _m), do: true

  defp open_notice(s, data) do
    case Notifications.target(data) do
      {:ok, room, sid} when is_map_key(s.machines, room) ->
        s = %{s | tap: {room, sid}}
        if s.machines[room].state == :connecting, do: s, else: resolve_tap(s, room)

      _ ->
        s
    end
  end

  # A tap waits for its machine's first listing (the app may have just
  # started). Then the session opens when it is live, else the machine's
  # sessions.
  defp resolve_tap(%{tap: {room, sid}} = s, room) do
    m = s.machines[room]
    live = m.state == :online && sid && Enum.find(m.sessions, &(&1.sid == sid))

    route =
      with %{link: link} <- live,
           {:ok, pid} <-
             Portal.Collab.join(link, machine: %{room: room, name: m.name, sid: sid}) do
        %{open: room, session: pid, machine: m.name}
      else
        _ -> %{open: room}
      end

    if screen = native().showing_screen(), do: send(screen, {:open_route, route})
    %{s | tap: nil}
  end

  defp resolve_tap(s, _room), do: s

  # Requests whose session is live now go to their owners.
  defp deliver(s, room) do
    live =
      for %{sid: sid} = session <- s.machines[room].sessions,
          sid != nil,
          into: %{},
          do: {sid, session}

    pending =
      Map.reject(s.pending, fn
        {{^room, sid}, owner} when is_map_key(live, sid) ->
          send(owner, {:machines_live, room, sid, live[sid]})
          true

        _ ->
          false
      end)

    %{s | pending: pending}
  end

  defp await(s, room, sid, owner) do
    s |> watch(owner) |> put_in([:pending, {room, sid}], owner) |> deliver(room)
  end

  defp watch(s, pid) do
    if Map.has_key?(s.refs, pid),
      do: s,
      else: put_in(s.refs[pid], Process.monitor(pid))
  end

  defp drop_watcher(s, ref) do
    case Enum.find(s.refs, fn {_pid, r} -> r == ref end) do
      {pid, _} ->
        %{
          s
          | refs: Map.delete(s.refs, pid),
            subs: MapSet.delete(s.subs, pid),
            pending: Map.reject(s.pending, fn {_key, owner} -> owner == pid end)
        }

      nil ->
        s
    end
  end

  defp push(s) do
    snapshot = snap(s)
    for pid <- s.subs, do: send(pid, {:machines, snapshot})
    s
  end

  defp snap(s) do
    s.machines
    |> Map.values()
    |> Enum.map(&Map.drop(&1, [:pairing, :dir, :ref, :push, :notices]))
    |> Enum.sort_by(&{String.downcase(&1.name), &1.room})
  end
end
