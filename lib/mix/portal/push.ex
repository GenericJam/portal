defmodule Mix.Portal.Push do
  @moduledoc """
  Push notifications from this Mac to the paired phones, for the Mac
  directory (`Mix.Portal.Host`) and `mix portal.push`: the credentials,
  the phones' push tokens, and sending through `mob_push` (FCM HTTP v1 for
  Android, APNs for iOS).

  The credentials live in `~/.config/portal/push/` (`$PORTAL_PUSH_DIR`
  overrides it), never in the repo:

    * `fcm-service-account.json`: a Firebase service account key. Its
      `project_id` names the Firebase project. Android then gets pushes.
    * `apns.json`: `%{"key_id", "team_id", "bundle_id", "key_file", "env"}`,
      where `key_file` is the APNs `.p8` key (a path, relative to the
      directory or absolute) and `env` is `"sandbox"` (the default) or
      `"production"`. iOS then gets pushes.

  The tokens are in `push_tokens.json` next to the host's config file,
  readable by this user only: `%{"v" => 1, "rooms" => %{room => [%{"platform",
  "token", "seen"}]}}`, at most 10 per directory room, newest first. A
  token is a secret: it never goes to a log or to the terminal.

  The sender is `MobPush`, or the module in the app env
  `config :portal, :push_sender` (a test's stand-in), which has `send/3`
  as `MobPush.send/3` and `available/0`.
  """

  require Logger

  @type platform :: :android | :ios
  @type token :: %{platform: platform(), token: String.t(), seen: integer()}
  @type tokens :: %{String.t() => [token()]}

  @callback available() :: [platform()]
  @callback send(String.t(), platform(), map()) :: :ok | {:error, term()}

  @v 1
  @max_tokens 10
  @default_dir "~/.config/portal/push"
  @platforms %{"android" => :android, "ios" => :ios}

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
  The platforms this Mac can push to: those with credentials (`credentials/1`),
  or the stand-in sender's.
  """
  @spec available() :: [platform()]
  def available do
    case Application.get_env(:portal, :push_sender) do
      nil -> dir() |> credentials() |> platforms()
      sender -> sender.available()
    end
  end

  @doc """
  Configures `mob_push` with the credentials and starts it, so `send/3`
  works: the platforms it can push to, `[]` without credentials. With a
  stand-in sender, its platforms.
  """
  @spec start() :: [platform()]
  def start do
    case Application.get_env(:portal, :push_sender) do
      nil -> start_mob_push(credentials())
      sender -> sender.available()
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

  defp platforms(credentials), do: Enum.filter([:android, :ios], &Map.has_key?(credentials, &1))

  # ── sending ──

  @doc """
  Sends `payload` (`%{title, body, data}`) to the phone with `token`.
  Never raises: a failure is `{:error, reason}`.
  """
  @spec send(String.t(), platform(), map()) :: :ok | {:error, term()}
  def send(token, platform, payload) do
    sender = Application.get_env(:portal, :push_sender, MobPush)
    sender.send(token, platform, payload)
  catch
    kind, reason -> {:error, {kind, Exception.format_banner(kind, reason)}}
  end

  @doc """
  True when the push service says the token is gone for good: FCM's
  UNREGISTERED, NOT_FOUND or an invalid registration token, APNs's
  BadDeviceToken or Unregistered.
  """
  @spec dead?(term()) :: boolean()
  def dead?(:device_token_not_found), do: true
  def dead?(:device_token_expired), do: true
  def dead?({:apns_error, reason}) when reason in ["BadDeviceToken", "Unregistered"], do: true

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
        other -> inspect(other)
      end

    String.replace(text, token, "<token>")
  end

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
