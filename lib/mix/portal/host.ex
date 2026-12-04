defmodule Mix.Portal.Host do
  @moduledoc """
  The Mac directory host (`mix portal.host`): hosts this Mac's directory
  room (`Portal.Collab.Directory`) on a Collab relay and publishes the
  Mac's shared omp sessions, with their control links, to the paired
  phones.

  The room is in the config file, `~/.config/portal/mac_host.json`
  (`$PORTAL_HOST_CONFIG` overrides it), written by `mix portal.pair`:
  `{"v": 2, "link": <room link>, "name": <Mac name>, "secret": <signing
  key>, "fallbacks": [<relay>]}`, readable by this user only. It holds the
  room key: whoever reads it can open every shared session on this Mac. A
  file from before fallbacks (`"v": 1`) has none.

  The room's relay is the link's (`wss://my.omp.sh` unless the pairing
  chose another). The `fallbacks` are other relays that hold the same room
  with the same key, for phones that can't reach the main one. The host
  keeps the room open on the main relay and on every fallback at once,
  each with its own socket and reconnects, so a relay that is down holds up
  none of the others. It logs a relay's outage once, and when it is back.
  A guest is `{relay, peer}`: a reply to a phone's `list` goes back on the
  relay it came in on, and a changed list goes to every relay with a phone
  on it. A relay that refuses the room for good (it is full) is left out.
  The host stops only when every relay refused it.

  The server publishes the list when a phone asks for it (a `list` frame),
  then, while at least one phone is in the room, asks omp again every 3 s
  and publishes when the list changed. Control links are asked once for
  each omp session generation. A session whose link omp didn't give is
  left out. When omp can't be asked, the list is empty and says why. After
  a reconnect it publishes nothing until a phone asks.

  The list also offers the 25 newest saved omp sessions that aren't
  shared (`Mix.Portal.Sessions`), each marked `open` when an omp on the
  Mac holds it (`omp session lease`). A phone's `resume` frame for one that
  isn't open starts it in Rex (`Mix.Portal.Rex`), sharing itself: it is
  `starting` until `omp collab list` lists it, then a shared session like
  the others. A start that fails, or that omp doesn't share within
  #{div(60_000, 1000)} s, carries an `error` until the phone tries again.

  The list also offers `folders`: the folders the newest saved sessions ran
  in (at most 12, newest use first, existing ones only). A phone's `new`
  frame starts a new omp session in Rex under the id the phone made, in one
  of those folders, with the phone's first message. It is refused when its
  id is one omp already has (shared, saved, or starting). It is in the
  list's `new` while it starts (`starting` until `omp collab list` lists
  it, then a shared session like the others), or with an `error` when it
  failed or omp didn't share it in time. The list keeps the 8
  newest of those.

  The omp overlay that turns sharing on is `omp-collab.yml` next to the
  config file (`overlay:` overrides it). It also loads omp's `notify_phone`
  tool (`priv/omp/portal-notify.ts`, see `Mix.Portal.Rex`).

  ## Notifications

  Each look at omp compares every session (by omp's session id) with the
  last look: a run that finished (`busy` true, then false) is a `done`
  notice, a session that waits for the user (`inputRequired` false, then
  true) an `input` notice. A session seen for the first time, or after
  more than #{div(15_000, 1000)} s without a look, or gone, makes none.
  The notes omp's `notify_phone` tool left in the spool directory
  (`Mix.Portal.Notices`, `spool:` overrides it) are read and deleted at
  each look, and each is an `agent` notice.

  The list carries the notices of the last 15 minutes (at most 20) and
  the platforms this Mac can push to (`Mix.Portal.Push`). A phone sends its
  push token in a `push` frame. The host keeps at most 10 per room in
  `push_tokens.json` next to the config file (`tokens:` overrides it), and
  pushes each notice to them, with this Mac's credentials or through the
  push relay. A token the push service says is gone is dropped. While the
  room has a token for a platform it can push to, the host asks omp every
  5 s (`push_ms:`) even with no phone in the room, so a closed Portal still
  hears about it.
  """

  use GenServer

  require Logger

  alias Mix.Portal.Notices
  alias Mix.Portal.Omp
  alias Mix.Portal.Push
  alias Mix.Portal.Rex
  alias Mix.Portal.Sessions
  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Socket

  @v 2
  @poll_ms 3_000
  @watch_ms 5_000
  @min_refresh_ms 1_000
  @max_guests 32
  # A relay socket that crashed starts again after this.
  @reopen_ms 5_000
  @max_stopped 25
  @max_folders 12
  @max_new 8
  @start_ms 60_000
  @push_ms 5_000
  # A look older than this says nothing about what changed since.
  @stale_ms 15_000
  @notice_ms 15 * 60_000
  @max_notices 20
  @default_dir "~/.config/portal"

  @type config :: %{
          link: Link.t(),
          name: String.t(),
          public_key: <<_::256>>,
          secret: binary(),
          fallbacks: [String.t()]
        }

  # ── config ──

  @doc "The config file: `$PORTAL_HOST_CONFIG`, or `~/.config/portal/mac_host.json`."
  @spec config_path() :: String.t()
  def config_path,
    do:
      System.get_env("PORTAL_HOST_CONFIG") ||
        Path.expand(Path.join(@default_dir, "mac_host.json"))

  @doc "Reads the config: `{:error, :missing}` when there is none yet."
  @spec load_config() :: {:ok, config()} | {:error, :missing | String.t()}
  def load_config do
    path = config_path()

    case File.read(path) do
      {:ok, text} -> parse_config(text, path)
      {:error, :enoent} -> {:error, :missing}
      {:error, reason} -> {:error, "Can't read #{path}: #{:file.format_error(reason)}."}
    end
  end

  defp parse_config(text, path) do
    with {:ok, %{"v" => v, "link" => l, "name" => name, "secret" => s} = json}
         when v in [1, @v] and is_binary(l) and is_binary(name) and is_binary(s) <-
           JSON.decode(text),
         {:ok, %Link{write_token: nil} = link} <- Link.parse(l),
         {:ok, <<_::256>> = secret} <- Base.url_decode64(s, padding: false),
         {:ok, fallbacks} <- stored_fallbacks(json, link) do
      {public_key, ^secret} = :crypto.generate_key(:eddsa, :ed25519, secret)

      {:ok,
       %{link: link, name: name, public_key: public_key, secret: secret, fallbacks: fallbacks}}
    else
      _ -> {:error, "#{path} is damaged. Run mix portal.pair --new to make a new one."}
    end
  end

  # A file from before fallbacks (v1) has none.
  defp stored_fallbacks(%{"v" => 1}, _link), do: {:ok, []}

  defp stored_fallbacks(%{"fallbacks" => urls}, link) when is_list(urls),
    do: Directory.fallbacks(urls, Link.relay(link))

  defp stored_fallbacks(_json, _link), do: :error

  @doc """
  Makes sure there is a config, and returns it. Creates one when there is
  none. Options:

    * `new: true`: a new room, so phones paired before stop seeing this Mac;
    * `name:` the Mac's name on the phone (default: its computer name);
    * `relay:` the relay URL, else `$PORTAL_RELAY`, else the config's, else
      `Portal.Collab.Link.default_relay/0`. Another relay than the
      config's means a new room;
    * `fallbacks:` the fallback relay URLs (`[]` for none), else
      `$PORTAL_RELAY_FALLBACK` (comma-separated), else the config's, else
      none. They hold the same room: changing them keeps it.

  Every relay is checked with `Portal.Collab.Link.relay_url/1`.
  """
  @spec ensure_config(keyword()) :: {:ok, config()} | {:error, String.t()}
  def ensure_config(opts \\ []) do
    with {:ok, relay} <- relay_option(opts[:relay] || env("PORTAL_RELAY")) do
      fallbacks = opts[:fallbacks] || env_list("PORTAL_RELAY_FALLBACK")

      case {load_config(), opts[:new] == true} do
        {{:error, sentence}, false} when is_binary(sentence) ->
          {:error, sentence}

        {{:ok, config}, new?} ->
          moved = move(config, relay, new?)
          update_config(config, moved, fallbacks || config.fallbacks, opts[:name])

        _missing_or_damaged ->
          create_config(relay || Link.default_relay(), fallbacks || [], opts[:name])
      end
    end
  end

  defp update_config(config, moved, fallbacks, name) do
    with {:ok, updated} <- set_fallbacks(moved, fallbacks) do
      updated = rename(updated, name)
      if updated == config, do: {:ok, config}, else: write_config(updated)
    end
  end

  defp create_config(relay, fallbacks, name) do
    {public_key, secret} = Directory.new_keys()

    config = %{
      link: Directory.new_room(relay),
      name: default_name(),
      public_key: public_key,
      secret: secret,
      fallbacks: []
    }

    with {:ok, config} <- set_fallbacks(config, fallbacks), do: write_config(rename(config, name))
  end

  defp relay_option(nil), do: {:ok, nil}
  defp relay_option(url), do: Link.relay_url(url)

  defp set_fallbacks(config, urls) do
    with {:ok, fallbacks} <- Directory.fallbacks(urls, Link.relay(config.link)),
         do: {:ok, %{config | fallbacks: fallbacks}}
  end

  defp env(name) do
    case System.get_env(name) do
      nil -> nil
      value -> if String.trim(value) == "", do: nil, else: String.trim(value)
    end
  end

  defp env_list(name) do
    case env(name) do
      nil -> nil
      value -> value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
    end
  end

  # A new room and signing key when asked, or a new room on another relay.
  defp move(config, relay, new?) do
    current = Link.relay(config.link)

    cond do
      new? ->
        {public_key, secret} = Directory.new_keys()
        link = Directory.new_room(relay || current)
        %{config | link: link, public_key: public_key, secret: secret}

      relay != nil and relay != current ->
        %{config | link: Directory.new_room(relay)}

      true ->
        config
    end
  end

  defp rename(config, name) when is_binary(name) do
    case String.trim(name) do
      "" -> config
      name -> %{config | name: name}
    end
  end

  defp rename(config, nil), do: config

  # Written to a file made private before the key is in it, then moved over
  # the old one.
  defp write_config(config) do
    path = config_path()
    tmp = path <> ".tmp"

    json =
      JSON.encode!(%{
        v: @v,
        link: Link.format(config.link),
        name: config.name,
        secret: Base.url_encode64(config.secret, padding: false),
        fallbacks: config.fallbacks
      })

    with :ok <- private_dir(Path.dirname(path)),
         _ <- File.rm(tmp),
         {:ok, io} <- File.open(tmp, [:write, :exclusive, :binary]),
         :ok <- write_private(io, tmp, json),
         :ok <- File.rename(tmp, path) do
      {:ok, config}
    else
      {:error, reason} ->
        File.rm(tmp)
        {:error, "Can't write #{path}: #{:file.format_error(reason)}."}
    end
  end

  defp write_private(io, tmp, json) do
    with :ok <- File.chmod(tmp, 0o600), do: IO.binwrite(io, json <> "\n")
  after
    File.close(io)
  end

  # Only a directory it makes, or the default one, is made private: a
  # config in a shared directory (a test's /tmp) leaves it alone.
  defp private_dir(dir) do
    cond do
      not File.dir?(dir) ->
        with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)

      dir == Path.expand(@default_dir) ->
        File.chmod(dir, 0o700)

      true ->
        :ok
    end
  end

  @doc "This Mac's name: its computer name, or else its host name."
  @spec default_name() :: String.t()
  def default_name do
    case System.find_executable("scutil") &&
           System.cmd("scutil", ["--get", "ComputerName"], stderr_to_stdout: true) do
      {out, 0} when out != "" -> String.trim(out)
      _ -> hostname()
    end
  end

  defp hostname do
    {:ok, name} = :inet.gethostname()
    to_string(name)
  end

  # ── server ──

  @doc """
  Starts the host. Options: `config:` (default: `load_config/0`), `poll_ms:`
  how often omp is asked while a phone is in the room, `push_ms:` how often
  while none is but the host can push, `overlay:` the omp overlay file for
  resumed sessions, `start_ms:` how long a resumed session may take to be
  shared (#{div(60_000, 1000)} s), `tokens:` the push token file and
  `spool:` the `notify_phone` spool directory.

  A host that loaded its config itself (no `config:`) reads it again every
  `watch_ms:` (5 s): after `mix portal.pair --new` it moves to the new
  room, so the old pairing code stops working at once, after a change of
  fallbacks it opens the room on the new set, and it stops when the config
  is gone. A `config:` without `fallbacks` has none.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    with {:ok, config} <- config(opts),
         {:ok, relays} <- connect(config) do
      watch_ms = if Keyword.has_key?(opts, :config), do: nil, else: opts[:watch_ms] || @watch_ms

      routes = Push.start()
      log_push(routes)
      tokens_path = opts[:tokens] || Push.tokens_path(config_path())

      {:ok,
       watch(%{
         config: config,
         # Index => %{host, url, socket, down, refused}: 0 is the main
         # relay, then the fallbacks. `down` while it reconnects, `refused`
         # the reason it refused the room for good.
         relays: relays,
         poll_ms: Keyword.get(opts, :poll_ms, @poll_ms),
         overlay: opts[:overlay] || Path.join(Path.dirname(config_path()), "omp-collab.yml"),
         start_ms: Keyword.get(opts, :start_ms, @start_ms),
         watch_ms: watch_ms,
         # {relay index, peer}
         guests: MapSet.new(),
         timer: nil,
         last: nil,
         refreshed: 0,
         # The list last sent (`last`), what it listed (`seen`), when (`sent`,
         # monotonic ms), and a timer to send it again to some relays
         # (`pending`).
         seen: nil,
         sent: nil,
         pending: nil,
         # The time on the last list signed: the next one is later.
         at: nil,
         links: %{},
         omp_error: nil,
         # Saved sessions: what was read of each file (`catalog`), those last
         # offered (`stopped`), those started and when they give up
         # (`starting`, sid => monotonic ms), and why a start failed (`failed`).
         catalog: %{},
         stopped: [],
         starting: %{},
         failed: %{},
         # The folders last offered, the session ids omp shared at the last
         # look, and the new sessions asked for (sid => %{cwd, at, deadline:
         # monotonic ms while starting, else nil, error}).
         folders: [],
         live: MapSet.new(),
         new: %{},
         # Notifications: how it pushes to each platform (`routes`) and so
         # the platforms it can push to, the stored tokens
         # (room => tokens), the spool directory, each session's state at
         # the last look (`states`, sid => %{busy, input}) and when that was
         # (`looked`, monotonic ms), the notices of the last 15 minutes with
         # a counter for their ids, and the push failures already logged.
         routes: routes,
         push: Map.keys(routes),
         push_ms: Keyword.get(opts, :push_ms, @push_ms),
         tokens_path: tokens_path,
         tokens: Push.load_tokens(tokens_path),
         spool: opts[:spool] || Notices.spool_dir(),
         states: %{},
         looked: nil,
         notices: [],
         notice_n: 0,
         push_errors: MapSet.new()
       })
       |> resume_polling()}
    else
      {:error, :missing} -> {:stop, "there is no Mac pairing yet: run mix portal.pair first"}
      {:error, reason} -> {:stop, reason}
    end
  end

  # A socket per relay, each with its own reconnects: a relay that is down
  # holds up none of the others.
  defp connect(config) do
    fallbacks = Map.get(config, :fallbacks, [])
    urls = [config.link.ws_url | Enum.map(fallbacks, &Link.on_relay(config.link, &1).ws_url)]

    urls
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{}}, fn {url, i}, {:ok, relays} ->
      relay = %{host: URI.parse(url).host, url: url, socket: nil, down: false, refused: nil}
      Logger.info("Mac directory: connecting to #{label(relay, i)}")

      case open(relay, config) do
        {:ok, socket} ->
          {:cont, {:ok, Map.put(relays, i, %{relay | socket: socket})}}

        {:error, reason} ->
          close_all(relays)
          {:halt, {:error, reason}}
      end
    end)
  end

  defp open(relay, config),
    do: Socket.start_link(relay.url, config.link.key, self(), role: :host)

  defp close_all(relays) do
    for {_i, %{socket: socket}} <- relays, socket != nil, do: Socket.close(socket)
    :ok
  end

  defp label(%{host: host}, 0), do: host
  defp label(%{host: host}, _fallback), do: "#{host} (fallback)"

  defp relay_index(s, socket),
    do: Enum.find_value(s.relays, fn {i, r} -> if r.socket == socket, do: i end)

  defp watch(%{watch_ms: nil} = s), do: s

  defp watch(s) do
    Process.send_after(self(), :watch, s.watch_ms)
    s
  end

  defp config(opts) do
    case Keyword.fetch(opts, :config) do
      {:ok, config} -> {:ok, Map.put_new(config, :fallbacks, [])}
      :error -> load_config()
    end
  end

  # The room key is in the config, the cached links and the last frame; the
  # signing key in the config; room ids in the relays' URLs. `seen` is a
  # digest only.
  @impl true
  def format_status(status) do
    Map.update(status, :state, nil, fn s ->
      config = %{s.config | link: :redacted, secret: :redacted}
      relays = Map.new(s.relays, fn {i, r} -> {i, %{r | url: :redacted}} end)

      %{
        s
        | config: config,
          relays: relays,
          links: :redacted,
          last: :redacted,
          tokens: :redacted
      }
    end)
  end

  @impl true
  def handle_info({:collab_socket, socket, msg}, s) do
    case relay_index(s, socket) do
      nil -> {:noreply, s}
      i -> on_socket(i, msg, s)
    end
  end

  # Only the resend still due: one superseded or from before a reconnect is
  # ignored.
  def handle_info({:send_last, tag}, %{pending: {_tref, tag, to}, last: last} = s)
      when last != nil,
      do: {:noreply, send_last(s, to)}

  def handle_info({:send_last, _tag}, s), do: {:noreply, s}

  def handle_info(:poll, s) do
    s = %{s | timer: nil}

    cond do
      MapSet.size(s.guests) > 0 -> {:noreply, s |> refresh(nil) |> schedule()}
      pushing?(s) -> {:noreply, s |> look() |> schedule()}
      true -> {:noreply, s}
    end
  end

  def handle_info(:watch, s) do
    case load_config() do
      {:ok, %{link: link, fallbacks: fallbacks} = config}
      when link == s.config.link and fallbacks == s.config.fallbacks ->
        # A new name only: the next poll sees a changed list and sends it.
        {:noreply, watch(%{s | config: config})}

      {:ok, config} ->
        if config.link == s.config.link,
          do: Logger.info("Mac directory: the fallback relays changed, reconnecting"),
          else: Logger.info("Mac directory: the pairing changed, moving to its new room")

        close_all(s.relays)

        s =
          %{cancel(s) | config: config, relays: %{}, guests: MapSet.new(), last: nil, seen: nil}
          |> drop_pending()

        case connect(config) do
          {:ok, relays} -> {:noreply, watch(resume_polling(%{s | relays: relays}))}
          {:error, reason} -> {:stop, {:shutdown, inspect(reason)}, s}
        end

      {:error, :missing} ->
        stop_refused(s, "the pairing was removed (mix portal.pair makes a new one)")

      # A failure (exit 1): launchd tries again, and the log says why.
      {:error, sentence} ->
        Logger.error("Mac directory: #{sentence}")
        {:stop, {:shutdown, sentence}, s}
    end
  end

  # A socket that stopped: after a refusal for good its relay is left out,
  # else (a crash) it starts again soon.
  def handle_info({:EXIT, socket, _reason}, s) do
    case relay_index(s, socket) do
      nil ->
        {:noreply, s}

      i ->
        s = drop_guests(put_in(s.relays[i].socket, nil), i)

        if s.relays[i].refused == nil do
          Logger.warning("Mac directory: the connection to #{label(s.relays[i], i)} stopped")
          Process.send_after(self(), {:reopen, i}, @reopen_ms)
        end

        {:noreply, s}
    end
  end

  # Only for a relay still without a socket: a reopen from before a move to
  # a new room finds a socket there, or no such relay.
  def handle_info({:reopen, i}, s) do
    case s.relays[i] do
      %{socket: nil, refused: nil} = relay ->
        case open(relay, s.config) do
          {:ok, socket} -> {:noreply, put_in(s.relays[i].socket, socket)}
          {:error, reason} -> {:stop, {:shutdown, inspect(reason)}, s}
        end

      _ ->
        {:noreply, s}
    end
  end

  def handle_info({:pushed, room, entry, result}, s),
    do: {:noreply, pushed(s, room, entry, result)}

  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s), do: close_all(s.relays)

  defp on_socket(i, :open, s) do
    relay = s.relays[i]

    if relay.down,
      do: Logger.info("Mac directory: #{label(relay, i)} is back"),
      else: Logger.info("Mac directory: connected to #{label(relay, i)} as host")

    {:noreply, drop_guests(put_in(s.relays[i].down, false), i)}
  end

  # A guest counts once a frame from it opened with the room key: anyone can
  # join the room at the relay, but only a paired phone keeps omp asked. The
  # relay names the guests, so at most #{@max_guests} count.
  defp on_socket(_i, {:control, %{"t" => "peer-joined"}}, s), do: {:noreply, s}

  defp on_socket(i, {:control, %{"t" => "peer-left", "peer" => peer}}, s) do
    guests = MapSet.delete(s.guests, {i, peer})

    if MapSet.size(s.guests) == 1 and guests == MapSet.new(),
      do: Logger.info("Mac directory: no phone connected")

    {:noreply, %{s | guests: guests}}
  end

  defp on_socket(i, {:frame, frame, peer}, s) do
    cond do
      Directory.list?(frame) ->
        {:noreply, s |> guest({i, peer}) |> asked(i) |> schedule()}

      match?({:ok, _sid}, Directory.resume_sid(frame)) ->
        {:ok, sid} = Directory.resume_sid(frame)
        {:noreply, s |> guest({i, peer}) |> resume(sid) |> refresh(i) |> schedule()}

      match?({:ok, _request}, Directory.new_request(frame)) ->
        {:ok, request} = Directory.new_request(frame)
        {:noreply, s |> guest({i, peer}) |> new_session(request) |> refresh(i) |> schedule()}

      match?({:ok, _push}, Directory.push_request(frame)) ->
        {:ok, %{platform: platform, token: token}} = Directory.push_request(frame)
        {:noreply, s |> guest({i, peer}) |> put_token(platform, token) |> schedule()}

      true ->
        {:noreply, s}
    end
  end

  # Logged once per outage: the socket keeps trying with growing waits.
  defp on_socket(i, {:closed, reason, true}, s) do
    relay = s.relays[i]

    unless relay.down,
      do: Logger.warning("Mac directory: #{label(relay, i)}: #{reason}, reconnecting")

    {:noreply, drop_guests(put_in(s.relays[i].down, true), i)}
  end

  # The relay refused the room for good (it is full): it is left out. When
  # every relay did, restarting wouldn't help, so the stop says so (`mix
  # portal.host` exits 0 then).
  defp on_socket(i, {:closed, reason, false}, s) do
    s = drop_guests(put_in(s.relays[i].refused, reason), i)

    if Enum.all?(s.relays, fn {_i, r} -> r.refused != nil end) do
      stop_refused(s, reason)
    else
      Logger.error("Mac directory: #{label(s.relays[i], i)}: #{reason}")
      {:noreply, s}
    end
  end

  defp on_socket(_i, _msg, s), do: {:noreply, s}

  defp stop_refused(s, reason) do
    Logger.error("Mac directory: #{reason}")
    {:stop, {:shutdown, {:refused, reason}}, s}
  end

  # A relay's guests are gone once it dropped or reconnected. With none left
  # anywhere, omp is asked only for pushes.
  defp drop_guests(s, i) do
    guests = MapSet.reject(s.guests, &match?({^i, _peer}, &1))
    s = %{s | guests: guests}
    if guests == MapSet.new(), do: s |> cancel() |> resume_polling(), else: s
  end

  # The first phone in the room drops the slower push-only poll, so the
  # next one comes at the phone's cadence.
  defp guest(s, guest) do
    first? = s.guests == MapSet.new()
    if first?, do: Logger.info("Mac directory: a phone connected")

    guests =
      if MapSet.size(s.guests) < @max_guests, do: MapSet.put(s.guests, guest), else: s.guests

    s = if first?, do: cancel(s), else: s
    %{s | guests: guests}
  end

  # Starts a session the last list offered, and not open or starting now.
  defp resume(s, sid) do
    entry = Enum.find(s.stopped, &(&1.sid == sid))

    cond do
      entry == nil or entry.open or Map.has_key?(s.starting, sid) ->
        s

      not File.dir?(entry.cwd) ->
        fail(s, sid, "Its folder #{entry.cwd} isn't on the Mac any more.")

      true ->
        case Rex.resume(entry, s.overlay) do
          :ok ->
            Logger.info("Mac directory: a phone resumed #{sid} in Rex")
            deadline = System.monotonic_time(:millisecond) + s.start_ms
            %{s | starting: Map.put(s.starting, sid, deadline), failed: Map.delete(s.failed, sid)}

          {:error, sentence} ->
            fail(s, sid, sentence)
        end
    end
  end

  # Starts a new omp session in a folder the last list offered, under an id
  # omp doesn't know yet. A known id (a replayed frame, or a session that
  # exists) starts nothing. This host offers no `agents`: it starts omp only.
  defp new_session(s, %{sid: sid, cwd: cwd} = request) do
    cond do
      known?(s, sid) ->
        s

      request.agent != "omp" ->
        new_failed(s, request, "This Mac starts omp sessions only.")

      not Enum.any?(s.folders, &(&1.path == cwd)) ->
        new_failed(s, request, "#{cwd} isn't one of the folders the Mac offers.")

      not File.dir?(cwd) ->
        new_failed(s, request, "Its folder #{cwd} isn't on the Mac any more.")

      true ->
        case Rex.new_session(request, s.overlay) do
          :ok ->
            Logger.info("Mac directory: a phone started a new session #{sid} in Rex")
            deadline = System.monotonic_time(:millisecond) + s.start_ms
            put_new(s, request, deadline, nil)

          {:error, sentence} ->
            new_failed(s, request, sentence)
        end
    end
  end

  defp known?(s, sid) do
    MapSet.member?(s.live, sid) or Map.has_key?(s.new, sid) or
      Map.has_key?(s.starting, sid) or Enum.any?(s.stopped, &(&1.sid == sid)) or
      Sessions.known?(sid)
  end

  defp new_failed(s, request, sentence) do
    Logger.warning("Mac directory: couldn't start the new session #{request.sid}: #{sentence}")
    put_new(s, request, nil, sentence)
  end

  # Keeps the #{@max_new} newest.
  defp put_new(s, %{sid: sid, cwd: cwd, agent: agent}, deadline, error) do
    entry = %{
      cwd: cwd,
      agent: agent,
      at: System.monotonic_time(),
      deadline: deadline,
      error: error
    }

    new =
      s.new
      |> Map.put(sid, entry)
      |> Enum.sort_by(fn {_sid, e} -> e.at end, :desc)
      |> Enum.take(@max_new)
      |> Map.new()

    %{s | new: new}
  end

  # The new sessions for the list, oldest first. An omp one names no agent,
  # as before agents.
  defp new_list(s) do
    s.new
    |> Enum.sort_by(fn {_sid, e} -> e.at end)
    |> Enum.map(fn {sid, e} ->
      entry = %{sid: sid, cwd: e.cwd, starting: e.deadline != nil, error: e.error}
      if e.agent == "omp", do: entry, else: Map.put(entry, :agent, e.agent)
    end)
  end

  defp fail(s, sid, sentence) do
    Logger.warning("Mac directory: couldn't resume #{sid}: #{sentence}")
    %{s | failed: Map.put(s.failed, sid, sentence)}
  end

  # A phone on relay `i` asked. Asks less than a second after the last look
  # at omp (a relay can replay a `list` frame) get the last list again, at
  # most once a second, without asking omp.
  defp asked(%{last: last, refreshed: at} = s, i) when last != nil do
    if System.monotonic_time(:millisecond) - at < @min_refresh_ms,
      do: send_soon(s, i),
      else: refresh(s, i)
  end

  defp asked(s, i), do: refresh(s, i)

  # The relays a resend is due on grow until it is sent.
  defp send_soon(%{pending: {tref, tag, to}} = s, i),
    do: %{s | pending: {tref, tag, MapSet.put(to, i)}}

  defp send_soon(s, i) do
    wait =
      if s.sent, do: @min_refresh_ms - (System.monotonic_time(:millisecond) - s.sent), else: 0

    if wait <= 0 do
      send_last(s, MapSet.new([i]))
    else
      tag = make_ref()
      %{s | pending: {Process.send_after(self(), {:send_last, tag}, wait), tag, MapSet.new([i])}}
    end
  end

  # Sends the last list on the relays `to`, and on those a resend was due
  # on. A relay without a socket (it refused the room) gets nothing.
  defp send_last(s, to) do
    to =
      case s.pending do
        {_tref, _tag, due} -> MapSet.union(to, due)
        nil -> to
      end

    for {i, %{socket: socket}} <- s.relays,
        socket != nil,
        MapSet.member?(to, i),
        do: Socket.send_frame(socket, s.last)

    drop_pending(%{s | sent: System.monotonic_time(:millisecond)})
  end

  defp drop_pending(%{pending: {tref, _tag, _to}} = s) do
    Process.cancel_timer(tref)
    %{s | pending: nil}
  end

  defp drop_pending(s), do: s

  # Publishes the list to the relay `asker` when a phone there asked (nil
  # when none did), and to every relay with a phone when it changed since
  # the last one sent. Each list is signed with a time that never goes back
  # while this host runs, even when the clock does (the phone drops a list
  # older than the last one it took).
  defp refresh(s, asker) do
    {pairs, s} = fetch(s)
    links = Enum.map(pairs, fn {host, link} -> {host, Link.format(link)} end)
    new = new_list(s)

    content =
      {s.config.name, links, s.stopped, s.folders, new, s.omp_error, s.push, s.notices}

    seen = :crypto.hash(:sha256, :erlang.term_to_binary(content, [:deterministic]))
    s = %{s | refreshed: System.monotonic_time(:millisecond)}
    changed? = s.seen != nil and seen != s.seen

    if asker != nil or changed? do
      at = max(System.os_time(:millisecond), (s.at || 0) + 1)
      mac = %{name: s.config.name, room: s.config.link.room_id, secret: s.config.secret}
      extra = [stopped: s.stopped, folders: s.folders, new: new, push: s.push, notices: s.notices]
      frame = Directory.sessions_frame(mac, pairs, s.omp_error, at, extra)
      send_last(%{s | last: frame, seen: seen, at: at}, targets(s, changed?, asker))
    else
      s
    end
  end

  # A changed list goes to every relay with a phone, and an asked one to the
  # relay the phone asked on.
  defp targets(s, changed?, asker) do
    to = if changed?, do: MapSet.new(s.guests, &elem(&1, 0)), else: MapSet.new()
    if asker, do: MapSet.put(to, asker), else: to
  end

  defp fetch(s) do
    case Omp.list() do
      {:ok, hosts} ->
        results = Enum.map(hosts, &{&1, with_link(&1, s.links)})
        pairs = for {host, {:ok, link}} <- results, do: {host, link}
        links = Map.new(results, fn {host, result} -> {link_key(host), result} end)
        if s.omp_error, do: Logger.info("Mac directory: omp answers again")
        live = MapSet.new(hosts, & &1["sessionId"])
        s = %{s | links: links, omp_error: nil, live: live}
        {pairs, s |> settle(live) |> settle_new(live) |> offer(live) |> observe(hosts)}

      {:error, sentence} ->
        if sentence != s.omp_error, do: Logger.warning("Mac directory: #{sentence}")
        {[], observe(%{s | omp_error: sentence, stopped: [], folders: []}, nil)}
    end
  end

  # A start is over once omp shares the session, or failed at its deadline.
  defp settle(s, live) do
    now = System.monotonic_time(:millisecond)

    {over, waiting} =
      Map.split_with(s.starting, fn {sid, deadline} ->
        MapSet.member?(live, sid) or now >= deadline
      end)

    late =
      for {sid, _deadline} <- over, not MapSet.member?(live, sid), into: %{} do
        Logger.warning("Mac directory: omp didn't share #{sid} in time")
        {sid, "omp didn't share it in time: look at its tab in Rex on the Mac."}
      end

    %{s | starting: waiting, failed: Map.merge(s.failed, late)}
  end

  # A new session is over once omp shares it (it is in `sessions` then), or
  # failed at its deadline.
  defp settle_new(s, live) do
    now = System.monotonic_time(:millisecond)

    new =
      for {sid, e} <- s.new, not MapSet.member?(live, sid), into: %{} do
        if e.deadline != nil and now >= e.deadline do
          Logger.warning("Mac directory: omp didn't share the new session #{sid} in time")
          error = "omp didn't share it in time: look at its tab in Rex on the Mac."
          {sid, %{e | deadline: nil, error: error}}
        else
          {sid, e}
        end
      end

    %{s | new: new}
  end

  # The newest saved sessions that aren't shared, each marked open when an
  # omp holds it, and the folders of the newest ones. `modified` and `used`
  # are to the minute, so a session written to
  # doesn't change the list on every poll.
  defp offer(s, live) do
    {entries, folders, catalog} = Sessions.newest(@max_stopped, @max_folders, live, s.catalog)
    folders = for f <- folders, do: %{f | used: div(f.used, 60_000) * 60_000}

    case Omp.lease(Enum.map(entries, & &1.sid)) do
      {:ok, held} ->
        stopped =
          for e <- entries do
            Map.merge(e, %{
              modified: div(e.modified, 60_000) * 60_000,
              open: MapSet.member?(held, e.sid),
              starting: Map.has_key?(s.starting, e.sid),
              error: s.failed[e.sid]
            })
          end

        failed = Map.take(s.failed, Enum.map(entries, & &1.sid))
        %{s | catalog: catalog, stopped: stopped, failed: failed, folders: folders}

      {:error, sentence} ->
        if sentence != s.omp_error, do: Logger.warning("Mac directory: #{sentence}")
        %{s | catalog: catalog, stopped: [], folders: [], omp_error: sentence}
    end
  end

  # A link is fetched once per room (`generation`). A failed fetch is tried
  # again at the next poll, and logged only when it first fails.
  defp with_link(host, links) do
    case Map.get(links, link_key(host)) do
      {:ok, _link} = cached -> cached
      previous -> fetch_link(host, previous)
    end
  end

  defp fetch_link(host, previous) do
    case Omp.link(host, false) do
      {:ok, _link} = ok ->
        ok

      {:error, sentence} = failed ->
        unless match?({:error, _}, previous),
          do: Logger.warning("Mac directory: left out a session: #{sentence}")

        failed
    end
  end

  defp link_key(host), do: {host["instanceId"], host["generation"]}

  defp schedule(%{timer: nil} = s) do
    ms = if MapSet.size(s.guests) > 0, do: s.poll_ms, else: s.push_ms
    %{s | timer: Process.send_after(self(), :poll, ms)}
  end

  defp schedule(s), do: s

  # Keeps asking omp with no phone in the room while a notice can be pushed.
  defp resume_polling(s), do: if(pushing?(s), do: schedule(s), else: s)

  defp pushing?(s),
    do: Enum.any?(Map.get(s.tokens, s.config.link.room_id, []), &(&1.platform in s.push))

  # ── notifications ──

  defp log_push(routes) when routes == %{},
    do:
      Logger.info(
        "Push: no credentials in #{Push.dir()} and the push relay is off, " <>
          "so phones are notified only while Portal is open"
      )

  defp log_push(routes) do
    names = Enum.map_join(routes, " and ", fn {p, route} -> platform_name(p) <> via(route) end)
    Logger.info("Push: notifying #{names}")
  end

  defp platform_name(:android), do: "Android phones (FCM)"
  defp platform_name(:ios), do: "iPhones (APNs)"

  defp via(:relay), do: " through the push relay"
  defp via(_local), do: ""

  defp put_token(s, platform, token) do
    room = s.config.link.room_id
    known? = Enum.any?(Map.get(s.tokens, room, []), &(&1.token == token))
    tokens = Push.add_token(s.tokens, room, platform, token, System.os_time(:millisecond))
    unless known?, do: Logger.info("Push: a phone registered for #{platform} notifications")
    save_tokens(%{s | tokens: tokens})
  end

  defp save_tokens(s) do
    case Push.save_tokens(s.tokens_path, s.tokens) do
      :ok -> s
      {:error, sentence} -> tap(s, fn _ -> Logger.warning("Push: #{sentence}") end)
    end
  end

  # A look at omp without a phone in the room: only for the notices.
  defp look(s) do
    case Omp.list() do
      {:ok, hosts} -> observe(s, hosts)
      {:error, _sentence} -> observe(s, nil)
    end
  end

  # The notices since the last look: the sessions' changes (`hosts` is
  # what omp listed, nil when it couldn't be asked) and the spooled notes.
  defp observe(s, hosts) do
    now = System.monotonic_time(:millisecond)
    since = System.os_time(:millisecond) - @notice_ms
    s = %{s | notices: Enum.filter(s.notices, &(&1.at > since))}

    {events, s} =
      if hosts do
        before = if s.looked != nil and now - s.looked <= @stale_ms, do: s.states
        {events, states} = Notices.transitions(before, hosts)
        {events, %{s | states: states, looked: now}}
      else
        {[], s}
      end

    s =
      Enum.reduce(events, s, fn {kind, host}, s ->
        title = Notices.title(host["sessionName"], host["cwd"])
        notify(s, kind, host["sessionId"], title, Notices.body(kind))
      end)

    s.spool
    |> Notices.take(since)
    |> Enum.reduce(s, &notify(&2, :agent, &1.sid, note_title(&1, hosts), &1.message))
  end

  # The note's own title, else its session's, else its folder.
  defp note_title(%{title: title}, _hosts) when is_binary(title), do: title

  defp note_title(note, hosts) do
    case note.sid && Enum.find(hosts || [], &(&1["sessionId"] == note.sid)) do
      %{} = host -> Notices.title(host["sessionName"], host["cwd"])
      _none -> Notices.title(nil, note.cwd)
    end
  end

  defp notify(s, kind, sid, title, body) do
    at = System.os_time(:millisecond)
    n = s.notice_n + 1
    sid = if Directory.sid?(sid), do: sid
    notice = %{id: "#{at}-#{n}", sid: sid, kind: kind, title: title, body: body, at: at}
    push_notice(s, notice)
    %{s | notices: Enum.take(s.notices ++ [notice], -@max_notices), notice_n: n}
  end

  # Sent from a task, so a slow push service never holds up the room. Each
  # answer comes back as `{:pushed, room, entry, result}`.
  defp push_notice(s, notice) do
    room = s.config.link.room_id
    targets = for t <- Map.get(s.tokens, room, []), t.platform in s.push, do: t

    if targets != [] do
      payload = payload(notice, s.config.name, room)
      host = self()
      routes = s.routes

      Task.start(fn -> push_all(host, room, targets, payload, routes) end)
    end
  end

  defp push_all(host, room, targets, payload, routes) do
    for t <- targets,
        do: send(host, {:pushed, room, t, Push.send(t.token, t.platform, payload, routes)})
  end

  defp payload(notice, name, room) do
    %{
      title: notice.title,
      body: "#{notice.body} · #{name}",
      data: %{
        "machine" => room,
        "sid" => notice.sid || "",
        "kind" => Atom.to_string(notice.kind),
        "notice" => notice.id
      }
    }
  end

  defp pushed(s, _room, _entry, :ok), do: s

  defp pushed(s, room, entry, {:error, reason}) do
    if Push.dead?(reason) do
      Logger.info("Push: a phone's #{entry.platform} token is gone, so it was dropped")
      save_tokens(%{s | tokens: Push.drop_token(s.tokens, room, entry.token)})
    else
      text = Push.describe(reason, entry.token)

      unless MapSet.member?(s.push_errors, text),
        do: Logger.warning("Push: a #{entry.platform} push failed: #{text}")

      %{s | push_errors: MapSet.put(s.push_errors, text)}
    end
  end

  defp cancel(%{timer: nil} = s), do: s

  defp cancel(%{timer: ref} = s) do
    Process.cancel_timer(ref)
    %{s | timer: nil}
  end
end
