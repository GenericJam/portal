defmodule Portal.Test.FakeNative do
  @moduledoc """
  `Portal.Native` for tests: each call tells a process what it was asked,
  and the test sends the native answer itself. That process is the caller
  (the screen, which is the test process under `Mob.ScreenCase`), or the
  one set with `config :portal, :fake_native_to, pid` (calls made by
  `Portal.Machines`).

  `paste/0` answers with `Process.put(:fake_paste, ...)`, `:empty` by
  default. `notification_status/0` answers `config :portal,
  :fake_notification_status` (`:undecided` by default) and
  `showing_screen/0` `config :portal, :fake_screen` (`nil` by default).
  """

  @behaviour Portal.Native

  @impl true
  def request_camera do
    send(self(), :requested_camera)
    :ok
  end

  @impl true
  def scan do
    send(self(), :scanning)
    :ok
  end

  @impl true
  def authenticate(reason) do
    send(self(), {:authenticating, reason})
    :ok
  end

  @impl true
  def paste, do: Process.get(:fake_paste, :empty)

  @impl true
  def request_notifications do
    tell({:requested_notifications, self()})
    :ok
  end

  @impl true
  def notification_status, do: Application.get_env(:portal, :fake_notification_status, :undecided)

  @impl true
  def register_push do
    tell({:registering_push, self()})
    :ok
  end

  @impl true
  def schedule_notification(opts) do
    tell({:scheduled, opts})
    :ok
  end

  @impl true
  def showing_screen, do: Application.get_env(:portal, :fake_screen)

  defp tell(message), do: send(Application.get_env(:portal, :fake_native_to, self()), message)
end
