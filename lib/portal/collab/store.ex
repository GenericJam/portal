defmodule Portal.Collab.Store do
  @moduledoc """
  The remote sessions this phone knows: one record per room, kept in the
  secure store (`MobSecureStore`, key `"collab:rooms"`) because each
  holds its link, a secret.

  A record is `%{"room", "link", "title", "cwd", "relay", "added", "seen"}`:
  `link` in omp's compact form (`Portal.Collab.Link.format/1`), the rest
  for the sessions menu, refreshed from the host's welcome. A session
  joined from a paired machine's directory also has `"machine_room"` (the
  directory room id), `"machine"` (the machine's name) and, when known,
  `"sid"` (omp's session id).

  Every change reads, edits and writes the one list, so changes run one at a
  time (a `:global` lock): two sessions welcomed at once both keep their
  record. A change is refused, not applied to an empty list, when the store
  can't be read.
  """

  @key "collab:rooms"
  @max 20
  @lock {__MODULE__, :rooms}

  @type room :: %{String.t() => String.t() | integer() | nil}

  @doc "All records, most recently seen first. `[]` when none or unreadable."
  @spec list() :: [room()]
  def list do
    case read() do
      {:ok, list} -> list
      {:error, _} -> []
    end
  end

  @doc "The record for `room`, or `nil`."
  @spec get(String.t()) :: room() | nil
  def get(room), do: Enum.find(list(), &(&1["room"] == room))

  @doc """
  Adds or updates the record for `room`, merging `fields` (string keys) over
  what's kept. Keeps the newest #{@max}.
  """
  @spec put(String.t(), map()) :: :ok | {:error, term()}
  def put(room, fields) do
    change(fn list ->
      now = System.os_time(:millisecond)
      {old, rest} = Enum.split_with(list, &(&1["room"] == room))
      base = List.first(old) || %{"room" => room, "added" => now}
      record = base |> Map.merge(fields) |> Map.put("seen", now)
      Enum.take([record | rest], @max)
    end)
  end

  @doc "Forgets `room` and its link."
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(room), do: change(&Enum.reject(&1, fn r -> r["room"] == room end))

  defp change(fun) do
    :global.trans(
      {@lock, self()},
      fn ->
        with {:ok, list} <- read(), do: save(fun.(list))
      end,
      [node()]
    )
  end

  defp read do
    case MobSecureStore.get(@key) do
      {:ok, json} ->
        case JSON.decode(json) do
          {:ok, list} when is_list(list) -> {:ok, Enum.filter(list, &record?/1) |> sort()}
          _ -> {:ok, []}
        end

      :error ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp record?(%{"room" => room, "link" => link}) when is_binary(room) and is_binary(link),
    do: true

  defp record?(_), do: false

  defp sort(list), do: Enum.sort_by(list, &(-seen(&1)))

  defp seen(%{"seen" => n}) when is_integer(n), do: n
  defp seen(_), do: 0

  defp save([]), do: MobSecureStore.delete(@key)
  defp save(list), do: MobSecureStore.put(@key, JSON.encode!(list))
end
