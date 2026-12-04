defmodule Portal.Test.FlakySecureStore do
  @moduledoc """
  The host's file store (`MobSecureStore.File`), except the operations named
  by `fail/1` return `{:error, :disk_full}`. App-wide (`config
  :mob_secure_store, :backend`), so tests using it are `async: false`.
  """
  @behaviour MobSecureStore

  alias MobSecureStore.File, as: Store

  @doc "Installs this store; `ops` (`:get`, `:put`, `:delete`) fail until `fail([])`."
  @spec install(list()) :: :ok
  def install(ops \\ []) do
    Application.put_env(:mob_secure_store, :backend, __MODULE__)
    fail(ops)
  end

  @spec fail(list()) :: :ok
  def fail(ops), do: Application.put_env(:portal, :flaky_secure_store, ops)

  @spec restore() :: :ok
  def restore do
    Application.delete_env(:mob_secure_store, :backend)
    Application.delete_env(:portal, :flaky_secure_store)
  end

  @impl true
  def get(key), do: unless_failing(:get, fn -> Store.get(key) end)

  @impl true
  def put(key, value), do: unless_failing(:put, fn -> Store.put(key, value) end)

  @impl true
  def delete(key), do: unless_failing(:delete, fn -> Store.delete(key) end)

  defp unless_failing(op, fun) do
    if op in Application.get_env(:portal, :flaky_secure_store, []),
      do: {:error, :disk_full},
      else: fun.()
  end
end
