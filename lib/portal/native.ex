defmodule Portal.Native do
  @moduledoc """
  The app's calls into the phone: the camera and notification permissions,
  the QR scanner (mob_scanner), the screen lock (mob_biometric), the
  clipboard, notifications (mob_notify) and the screen showing.

  Swappable through `config :portal, :native, Module`, so host tests run
  without the NIFs. On the host they aren't loaded and these return
  `{:error, :unavailable}` (or `:unknown`, `nil`) instead of raising.

  Each answer arrives at the calling process as a message:

    * `request_camera/0`: `{:permission, :camera, :granted | :denied}`;
    * `request_notifications/0`: `{:permission, :notifications, :granted | :denied}`;
    * `register_push/0`: `{:push_token, :android | :ios, token}`, or
      `{:push_token_error, :android, reason}`. The caller also gets the
      notification taps (`{:notification, notification}`) while it lives;
    * `scan/0`: `{:scan, :result, %{value: text}}`, `{:scan, :cancelled}`,
      `{:scan, :permission_denied}` or `{:scan, :not_available}`;
    * `authenticate/1`: `{:biometric, :success | :failure | :not_available}`.

  `paste/0`, `notification_status/0`, `schedule_notification/1` and
  `showing_screen/0` answer at once.
  """

  @callback request_camera() :: :ok | {:error, term()}
  @callback scan() :: :ok | {:error, term()}
  @callback authenticate(reason :: String.t()) :: :ok | {:error, term()}
  @callback paste() :: {:ok, String.t()} | :empty | {:error, term()}
  @callback request_notifications() :: :ok | {:error, term()}
  @callback notification_status() :: :granted | :denied | :undecided | :unknown
  @callback register_push() :: :ok | {:error, term()}
  @callback schedule_notification(keyword()) :: :ok | {:error, term()}
  @callback showing_screen() :: pid() | nil

  @behaviour __MODULE__

  @doc "The module in use: `config :portal, :native`, else this one."
  @spec impl() :: module()
  def impl, do: Application.get_env(:portal, :native, __MODULE__)

  @impl true
  def request_camera do
    _ = Mob.Permissions.request(nil, :camera)
    :ok
  rescue
    _ in [ErlangError, UndefinedFunctionError] -> {:error, :unavailable}
  end

  @impl true
  def scan do
    _ = MobScanner.scan(nil, formats: [:qr])
    :ok
  rescue
    _ in [ErlangError, UndefinedFunctionError] -> {:error, :unavailable}
  end

  @impl true
  def authenticate(reason) do
    _ = MobBiometric.authenticate(nil, reason: reason)
    :ok
  rescue
    _ in [ErlangError, UndefinedFunctionError] -> {:error, :unavailable}
  end

  @impl true
  def paste do
    case Mob.Clipboard.get(nil) do
      {:clipboard, :ok, text} -> {:ok, text}
      {:clipboard, :empty} -> :empty
    end
  rescue
    _ in [ErlangError, UndefinedFunctionError] -> {:error, :unavailable}
  end

  @impl true
  def request_notifications do
    _ = Mob.Permissions.request(nil, :notifications)
    :ok
  rescue
    _ in [ErlangError, UndefinedFunctionError] -> {:error, :unavailable}
  end

  # Android answers only :authorized or :denied (it can't tell a choice not
  # made yet), iOS also :not_determined and its provisional kinds.
  @impl true
  def notification_status do
    case :mob_notify_nif.notify_permission_status() do
      {:ok, status} when status in [:authorized, :provisional, :ephemeral] -> :granted
      {:ok, :denied} -> :denied
      {:ok, :not_determined} -> :undecided
      _ -> :unknown
    end
  rescue
    _ in [ErlangError, UndefinedFunctionError] -> :unknown
  end

  @impl true
  def register_push do
    _ = MobNotify.register_push(nil)
    :ok
  rescue
    _ in [ErlangError, UndefinedFunctionError] -> {:error, :unavailable}
  end

  @impl true
  def schedule_notification(opts) do
    _ = MobNotify.schedule(nil, opts)
    :ok
  rescue
    _ in [ErlangError, UndefinedFunctionError] -> {:error, :unavailable}
  end

  # The navigation owner registered as :mob_screen knows which screen is
  # current. Only that screen may navigate.
  @impl true
  def showing_screen do
    case Process.whereis(:mob_screen) do
      nil -> nil
      router -> Mob.Screen.get_screen_pid(router)
    end
  catch
    :exit, _ -> nil
  end
end
