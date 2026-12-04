defmodule Mix.Portal.Push do
  @moduledoc """
  Push notifications from this Mac to the paired phones, for the Mac
  directory (`Mix.Portal.Host`) and `mix portal.push`: the credentials,
  the phones' push tokens, and sending, through `mob_push` (FCM HTTP v1 for
  Android, APNs for iOS) with this Mac's own credentials, else through the
  push relay.

  The credentials live in `~/.config/portal/push/` (`$PORTAL_PUSH_DIR`
  overrides it), never in the repo:

    * `fcm-service-account.json`: a Firebase service account key. Its
      `project_id` names the Firebase project. Android then gets pushes.
    * `apns.json`: `%{"key_id", "team_id", "bundle_id", "key_file", "env"}`,
      where `key_file` is the APNs `.p8` key (a path, relative to the
      directory or absolute) and `env` is `"sandbox"` (the default) or
      `"production"`. iOS then gets pushes.

  A platform without credentials here goes through the push relay
  (`relay_url/0`): `POST` `%{"v" => 1, "platform", "token", "title", "body",
  "data"}` as JSON, and the relay sends it with the app's own credentials
  (APNs production, for TestFlight and App Store builds). The relay answers
  200 when sent, 410 when the token is gone, and 400, 429, 502 or 503
  otherwise. Local credentials win, but an iPhone token local APNs calls a
  `BadDeviceToken` (a production token, sent to sandbox) is tried again
  through the relay.

  The tokens are in `push_tokens.json` next to the host's config file,
  readable by this user only: `%{"v" => 1, "rooms" => %{room => [%{"platform",
  "token", "seen"}]}}`, at most 10 per directory room, newest first. A
  token is a secret: it never goes to a log or to the terminal.

  The local sender is `MobPush`, or the module in the app env
  `config :portal, :push_sender` (a test's stand-in), which has `send/3`
  as `MobPush.send/3` and `available/0`, the platforms it has credentials for.
  """

  require Logger

  @type platform :: :android | :ios
  @type token :: %{platform: platform(), token: String.t(), seen: integer()}
  @type tokens :: %{String.t() => [token()]}
  @type routes :: %{optional(platform()) => :local | :relay}

  @callback available() :: [platform()]
  @callback send(String.t(), platform(), map()) :: :ok | {:error, term()}

  @v 1
  @max_tokens 10
  @default_dir "~/.config/portal/push"
  @platforms %{"android" => :android, "ios" => :ios}
  @default_relay "https://genericjam.com/portal/push"
  # The relay's limits, in bytes: longer text is cut, other data left out.
  @max_title 200
  @max_body 1000
  @max_value 256
  @max_request 8192
  @data_keys ["machine", "sid", "kind", "notice"]
  @relay_timeout 15_000

  # ── credentials ──

  @doc "The credentials directory: `$PORTAL_PUSH_DIR`, or `~/.config/portal/push`."
  @spec dir() :: String.t()
  def dir, do: System.get_env("PORTAL_PUSH_DIR") || Path.expand(@default_dir)

  @doc """
  The usable credentials in `dir`: `mob_push`'s `:fcm` config under
  `:android`, its `:apns` config under `:ios`. A file that is missing or
  incomplete leaves its platform out.
  """
  @spec credentials(String.t()) :: %{optional(platform()) => keyword()}
  def credentials(dir \\ dir()) do
    for {platform, config} <- [android: fcm(dir), ios: apns(dir)], config != nil, into: %{} do
      {platform, config}
    end
  end

  defp fcm(dir) do
    path = Path.join(dir, "fcm-service-account.json")

    with {:ok, text} <- File.read(path),
         {:ok, %{"project_id" => project, "client_email" => email, "private_key" => key}}
         when is_binary(project) and is_binary(email) and is_binary(key) <- JSON.decode(text) do
      [project_id: project, service_account_key: path]
    else
      _ -> nil
    end
  end

  defp apns(dir) do
    with {:ok, text} <- File.read(Path.join(dir, "apns.json")),
         {:ok,
          %{"key_id" => key_id, "team_id" => team, "bundle_id" => bundle, "key_file" => file} = c}
         when is_binary(key_id) and is_binary(team) and is_binary(bundle) and is_binary(file) <-
           JSON.decode(text),
         key_file = Path.expand(file, dir),
         true <- File.regular?(key_file) do
      env = if c["env"] == "production", do: :production, else: :sandbox
      [key_id: key_id, team_id: team, bundle_id: bundle, key_file: key_file, env: env]
    else
      _ -> nil
    end
  end

  @doc """
  The push relay's URL: `$PORTAL_PUSH_RELAY`, else #{@default_relay}.
  nil when `$PORTAL_PUSH_RELAY` is `off`.
  """
  @spec relay_url() :: String.t() | nil
  def relay_url do
    case System.get_env("PORTAL_PUSH_RELAY") do
      "off" -> nil
      url when url in [nil, ""] -> @default_relay
      url -> url
    end
  end

  @doc """
  How this Mac would push to each platform: `:local` with its own
  credentials (`credentials/1`, or the stand-in sender's platforms), else
  `:relay` when the relay is on. A platform it can't push to is left out.
  """
  @spec routes() :: routes()
  def routes do
    case Application.get_env(:portal, :push_sender) do
      nil -> dir() |> credentials() |> platforms() |> routes()
      sender -> routes(sender.available())
    end
  end

  defp routes(local) do
    relay? = relay_url() != nil

    for platform <- [:android, :ios], platform in local or relay?, into: %{} do
      {platform, if(platform in local, do: :local, else: :relay)}
    end
  end

  @doc "The platforms this Mac can push to (`routes/0`)."
  @spec available() :: [platform()]
  def available, do: platforms(routes())

  @doc """
  Configures `mob_push` with the local credentials and starts it: the
  routes `send/4` takes. A platform `mob_push` can't push to for want of
  credentials, or because it didn't start, goes through the relay.
  """
  @spec start() :: routes()
  def start do
    case Application.get_env(:portal, :push_sender) do
      nil -> routes(start_mob_push(credentials()))
      sender -> routes(sender.available())
    end
  end

  defp start_mob_push(credentials) when credentials == %{}, do: []

  defp start_mob_push(credentials) do
    if config = credentials[:android], do: Application.put_env(:mob_push, :fcm, config)
    if config = credentials[:ios], do: Application.put_env(:mob_push, :apns, config)

    case Application.ensure_all_started(:mob_push) do
      {:ok, _apps} ->
        platforms(credentials)

      {:error, reason} ->
        Logger.error("Push: mob_push didn't start: #{inspect(reason)}")
        []
    end
  end

  defp platforms(map), do: Enum.filter([:android, :ios], &Map.has_key?(map, &1))

  # ── sending ──

  @doc """
  Sends `payload` (`%{title, body, data}`) to the phone with `token`, the
  way `routes` (from `start/0`) says: with local credentials, else through
  the relay. Never raises: a failure is `{:error, reason}`.
  """
  @spec send(String.t(), platform(), map(), routes()) :: :ok | {:error, term()}
  def send(token, platform, payload, routes) do
    if routes[platform] == :local,
      do: send_local(token, platform, payload),
      else: relay(token, platform, payload)
  catch
    kind, reason -> {:error, {kind, Exception.format_banner(kind, reason)}}
  end

  defp send_local(token, platform, payload) do
    sender = Application.get_env(:portal, :push_sender, MobPush)
    local_result(sender.send(token, platform, payload), token, platform, payload)
  end

  # A production token (TestFlight, App Store) sent to sandbox APNs.
  defp local_result({:error, {:apns_error, "BadDeviceToken"}} = error, token, :ios, payload),
    do: if(relay_url(), do: relay(token, :ios, payload), else: error)

  defp local_result(result, _token, _platform, _payload), do: result

  defp relay(token, platform, payload) do
    case relay_url() do
      nil -> {:error, {:relay, :off}}
      url -> url |> post(relay_body(token, platform, payload)) |> relay_result()
    end
  end

  # The request, at most @max_request bytes: the body is cut further when
  # JSON's escapes make it longer.
  defp relay_body(token, platform, payload) do
    data =
      for {key, value} <- Map.get(payload, :data, %{}),
          key in @data_keys and is_binary(value),
          into: %{},
          do: {key, truncate(value, @max_value)}

    fields = %{
      v: 1,
      platform: Atom.to_string(platform),
      token: token,
      title: truncate(Map.get(payload, :title, ""), @max_title),
      data: data
    }

    fit(fields, truncate(Map.get(payload, :body, ""), @max_body))
  end

  defp fit(fields, body) do
    json = JSON.encode!(Map.put(fields, :body, body))
    over = byte_size(json) - @max_request

    if over <= 0 or body == "" do
      json
    else
      # The body loses its share of the excess: its bytes as the JSON has them.
      size = byte_size(body)
      escaped = byte_size(JSON.encode!(body)) - 2
      keep = size - div(over * size + escaped - 1, escaped)
      fit(fields, if(keep > byte_size("…"), do: truncate(body, keep), else: ""))
    end
  end

  @doc """
  `text` in at most `max` bytes: cut on a UTF-8 character boundary and
  ended with `…` when it is longer.
  """
  @spec truncate(String.t(), pos_integer()) :: String.t()
  def truncate(text, max) do
    text = String.replace_invalid(text)
    if byte_size(text) <= max, do: text, else: cut(text, max - byte_size("…")) <> "…"
  end

  # The first `n` bytes of `text`, fewer when byte `n` continues a character.
  defp cut(text, n) do
    case text do
      <<_head::binary-size(^n), byte, _rest::binary>> when byte in 0x80..0xBF -> cut(text, n - 1)
      <<head::binary-size(^n), _rest::binary>> -> head
    end
  end

  # :httpc, not mob_push's Req: only the Mac pushes, and only under mix. The
  # OS trust store, not CAStore: a network that inspects TLS (Cloudflare WARP,
  # a company proxy) signs with a CA the OS trusts and CAStore doesn't.
  defp post(url, body) do
    with {:ok, _apps} <- Application.ensure_all_started([:inets, :ssl]) do
      request = {String.to_charlist(url), [], ~c"application/json", body}

      options = [
        timeout: @relay_timeout,
        connect_timeout: @relay_timeout,
        autoredirect: false,
        ssl: [
          verify: :verify_peer,
          cacerts: :public_key.cacerts_get(),
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]
      ]

      :httpc.request(:post, request, options, body_format: :binary)
    end
  end

  defp relay_result({:ok, {{_version, status, _phrase}, _headers, body}}) do
    case {status, JSON.decode(body)} do
      {200, _json} -> :ok
      {410, _json} -> {:error, {:relay, :gone}}
      {429, _json} -> {:error, {:relay, :rate_limited}}
      {503, _json} -> {:error, {:relay, :unavailable}}
      {400, {:ok, %{"reason" => why}}} when is_binary(why) -> {:error, {:relay, {:invalid, why}}}
      {502, {:ok, %{"reason" => why}}} when is_binary(why) -> {:error, {:relay, {:upstream, why}}}
      {status, _json} -> {:error, {:relay, status}}
    end
  end

  defp relay_result({:error, reason}), do: {:error, {:relay, {:unreachable, reason}}}

  @doc """
  True when the push service says the token is gone for good: FCM's
  UNREGISTERED, NOT_FOUND or an invalid registration token, APNs's
  BadDeviceToken or Unregistered, the relay's 410.
  """
  @spec dead?(term()) :: boolean()
  def dead?(:device_token_not_found), do: true
  def dead?(:device_token_expired), do: true
  def dead?({:apns_error, reason}) when reason in ["BadDeviceToken", "Unregistered"], do: true
  def dead?({:relay, :gone}), do: true

  def dead?({:fcm_error, status, message}) when status in [400, 404] and is_binary(message),
    do: message =~ ~r/registration token|UNREGISTERED|NOT_FOUND|not found/i

  def dead?(_reason), do: false

  @doc "A failure `reason` as text for a log, without `token` in it."
  @spec describe(term(), String.t()) :: String.t()
  def describe(reason, token) do
    text =
      case reason do
        :auth_failed -> "the push service refused the credentials"
        :device_token_not_found -> "FCM doesn't know the token"
        :device_token_expired -> "APNs says the token is no longer valid"
        {:apns_error, why} when is_binary(why) -> "APNs said #{why}"
        {:fcm_error, status, why} when is_binary(why) -> "FCM said #{status}: #{why}"
        {:relay, why} -> relay_text(why)
        other -> inspect(other)
      end

    String.replace(text, token, "<token>")
  end

  defp relay_text(:off), do: "no credentials on this Mac, and the push relay is off"
  defp relay_text(:gone), do: "the push relay says the token is gone"
  defp relay_text(:rate_limited), do: "the push relay says too many pushes, try later"
  defp relay_text(:unavailable), do: "the push relay can't push to this platform"
  defp relay_text({:invalid, why}), do: "the push relay refused the push: #{why}"
  defp relay_text({:upstream, why}), do: "the push relay's push service failed: #{why}"
  defp relay_text({:unreachable, why}), do: "can't reach the push relay: #{inspect(why)}"
  defp relay_text(status) when is_integer(status), do: "the push relay answered HTTP #{status}"

  # ── tokens ──

  @doc "The token file of the host whose config is `config_path`."
  @spec tokens_path(String.t()) :: String.t()
  def tokens_path(config_path), do: Path.join(Path.dirname(config_path), "push_tokens.json")

  @doc "The stored tokens per directory room: `%{}` when there is no file, or a damaged one."
  @spec load_tokens(String.t()) :: tokens()
  def load_tokens(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{"v" => @v, "rooms" => rooms}} when is_map(rooms) <- JSON.decode(text) do
      for {room, entries} <- rooms, is_binary(room), is_list(entries), into: %{} do
        {room, entries |> Enum.flat_map(&entry/1) |> Enum.take(@max_tokens)}
      end
    else
      _ -> %{}
    end
  end

  defp entry(%{"platform" => platform, "token" => token} = e)
       when is_map_key(@platforms, platform) and is_binary(token) do
    seen = if is_integer(e["seen"]), do: e["seen"], else: 0
    [%{platform: Map.fetch!(@platforms, platform), token: token, seen: seen}]
  end

  defp entry(_other), do: []

  @doc """
  Puts `token` first in `room`'s tokens, seen at `now` (ms): once, and at
  most #{@max_tokens} per room.
  """
  @spec add_token(tokens(), String.t(), platform(), String.t(), integer()) :: tokens()
  def add_token(tokens, room, platform, token, now) do
    entry = %{platform: platform, token: token, seen: now}
    rest = tokens |> Map.get(room, []) |> Enum.reject(&(&1.token == token))
    Map.put(tokens, room, Enum.take([entry | rest], @max_tokens))
  end

  @doc "Drops `token` from `room`'s tokens."
  @spec drop_token(tokens(), String.t(), String.t()) :: tokens()
  def drop_token(tokens, room, token) do
    case Map.fetch(tokens, room) do
      {:ok, entries} -> Map.put(tokens, room, Enum.reject(entries, &(&1.token == token)))
      :error -> tokens
    end
  end

  @doc """
  Writes the tokens to `path`, readable by this user only: a new file made
  private before the tokens are in it, then moved over the old one.
  """
  @spec save_tokens(String.t(), tokens()) :: :ok | {:error, String.t()}
  def save_tokens(path, tokens) do
    tmp = path <> ".tmp"

    rooms =
      for {room, entries} <- tokens, entries != [], into: %{} do
        {room, Enum.map(entries, &Map.update!(&1, :platform, fn p -> Atom.to_string(p) end))}
      end

    json = JSON.encode!(%{v: @v, rooms: rooms})

    with :ok <- File.mkdir_p(Path.dirname(path)),
         _ <- File.rm(tmp),
         {:ok, io} <- File.open(tmp, [:write, :exclusive, :binary]),
         :ok <- write_private(io, tmp, json),
         :ok <- File.rename(tmp, path) do
      :ok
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
end
