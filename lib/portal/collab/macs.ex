defmodule Portal.Collab.Macs do
  @moduledoc """
  The Macs this phone is paired with (`mix portal.pair`,
  `Portal.Collab.Directory`): one record per Mac, keyed by its directory
  room id, kept in the secure store (`MobSecureStore`, key
  `"collab:macs"`) because each holds the room's link, a secret.

  A record is `%{"room", "name", "link", "key", "fallbacks", "paired"}`:
  `link` in omp's compact form (`Portal.Collab.Link.format/1`), `key` the
  public key that signs the Mac's lists (base64url), `fallbacks` the relays
  the pairing code named for the same room (origins, `[]` when none, left
  out of records from before them), `paired` when it was paired (ms).

  Changes run one at a time (a `:global` lock), like `Portal.Collab.Store`.
  A change is refused, not applied to an empty list, when the store can't be
  read.
  """

  alias Portal.Collab.Directory
  alias Portal.Collab.Link

  @key "collab:macs"
  @max 20
  @lock {__MODULE__, :macs}

  @type mac :: %{String.t() => String.t() | integer()}

  @doc "All paired Macs, most recently paired first. `[]` when none or unreadable."
  @spec list() :: [mac()]
  def list do
    case read() do
      {:ok, list} -> list
      {:error, _} -> []
    end
  end

  @doc "The record for the Mac whose directory room is `room`, or `nil`."
  @spec get(String.t()) :: mac() | nil
  def get(room), do: Enum.find(list(), &(&1["room"] == room))

  @doc """
  Pairs with a Mac (a pairing from `Portal.Collab.Directory.from_text/1`).
  Pairing again with the same room replaces its record. Keeps the newest
  #{@max}.
  """
  @spec put(Directory.pairing()) :: :ok | {:error, term()}
  def put(
        %{link: %Link{room_id: room} = link, name: name, public_key: <<_::256>> = key} = pairing
      )
      when is_binary(name) do
    record = %{
      "room" => room,
      "name" => name,
      "link" => Link.format(link),
      "key" => Base.url_encode64(key, padding: false),
      "fallbacks" => Map.get(pairing, :fallbacks, []),
      "paired" => System.os_time(:millisecond)
    }

    change(fn list -> Enum.take([record | Enum.reject(list, &(&1["room"] == room))], @max) end)
  end

  @doc "Forgets the Mac whose directory room is `room`, and its link."
  @spec delete(String.t()) :: :ok | {:error, term()}
  def delete(room), do: change(&Enum.reject(&1, fn m -> m["room"] == room end))

  @doc """
  The pairing of the Mac whose room is `room`: its parsed directory room
  link, name, public key and fallback relays. `nil` when it isn't paired
  (or its record doesn't hold a valid one). A record without valid
  fallbacks has none.
  """
  @spec pairing(String.t()) :: Directory.pairing() | nil
  def pairing(room) do
    with %{"link" => text, "name" => name, "key" => key} = record <- get(room),
         {:ok, %Link{} = link} <- Link.parse(text),
         {:ok, <<_::256>> = public_key} <- Base.url_decode64(key, padding: false) do
      %{link: link, name: name, public_key: public_key, fallbacks: fallbacks(record, link)}
    else
      _ -> nil
    end
  end

  defp fallbacks(%{"fallbacks" => urls}, link) when is_list(urls) do
    case Directory.fallbacks(urls, Link.relay(link)) do
      {:ok, origins} -> origins
      {:error, _} -> []
    end
  end

  defp fallbacks(_record, _link), do: []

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

  defp record?(%{"room" => room, "name" => name, "link" => link, "key" => key})
       when is_binary(room) and is_binary(name) and is_binary(link) and is_binary(key),
       do: true

  defp record?(_), do: false

  defp sort(list), do: Enum.sort_by(list, &(-paired(&1)))

  defp paired(%{"paired" => n}) when is_integer(n), do: n
  defp paired(_), do: 0

  defp save([]), do: MobSecureStore.delete(@key)
  defp save(list), do: MobSecureStore.put(@key, JSON.encode!(list))
end
