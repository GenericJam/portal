defmodule Portal.Notifications do
  @moduledoc """
  The phone's side of notifications, for `Portal.Machines`: the push token
  and whether the phone asked for the permission (both kept in the secure
  store), the local notification for a machine's notice, which notices are
  new, and the session a tapped notification points at.

  A notice is one entry of a listing's `notices`
  (`Portal.Collab.Directory.parse_sessions/3`). Its notification shows the
  session's title, and its body followed by " · " and the machine's name.
  Its data names the machine's directory room, the omp session id, the kind
  and the notice id, like the push the machine sends for it.
  """

  @push_key "notify:push"
  @asked_key "notify:asked"
  @seen_max 100

  @type push :: %{platform: :android | :ios, token: String.t()}

  @doc "The push token kept from an earlier start, or `nil`."
  @spec load_push() :: push() | nil
  def load_push do
    with {:ok, json} <- MobSecureStore.get(@push_key),
         {:ok, %{"platform" => platform, "token" => token}} when is_binary(token) <-
           JSON.decode(json),
         {:ok, platform} <- platform(platform) do
      %{platform: platform, token: token}
    else
      _ -> nil
    end
  end

  @doc "Keeps the push token for the next start."
  @spec save_push(push()) :: :ok | {:error, term()}
  def save_push(%{platform: platform, token: token}),
    do:
      MobSecureStore.put(
        @push_key,
        JSON.encode!(%{"platform" => Atom.to_string(platform), "token" => token})
      )

  @doc "Whether this phone asked for the notifications permission before."
  @spec asked?() :: boolean()
  def asked?, do: MobSecureStore.get(@asked_key) == {:ok, "true"}

  @doc "Remembers that this phone asked for the notifications permission."
  @spec mark_asked() :: :ok | {:error, term()}
  def mark_asked, do: MobSecureStore.put(@asked_key, "true")

  @doc """
  The notices in `notices` whose ids aren't in `seen`, and `seen` with
  them added (the newest #{@seen_max} ids).
  """
  @spec fresh([map()], [String.t()]) :: {[map()], [String.t()]}
  def fresh(notices, seen) do
    new = Enum.reject(notices, &(&1.id in seen))
    {new, Enum.take(Enum.reverse(Enum.map(new, & &1.id)) ++ seen, @seen_max)}
  end

  @doc "The ids of `notices`, newest first, for `fresh/2`."
  @spec ids([map()]) :: [String.t()]
  def ids(notices), do: notices |> Enum.map(& &1.id) |> Enum.reverse() |> Enum.take(@seen_max)

  @doc """
  The `MobNotify.schedule/2` options for `notice`, from the machine with
  directory room `room` and name `name`. It shows at once, and its id
  (`"notice-"` and the notice's id) keeps it from showing twice.
  """
  @spec local(map(), String.t(), String.t()) :: keyword()
  def local(notice, room, name) do
    [
      id: "notice-" <> notice.id,
      title: title(notice.title),
      body: notice.body <> " · " <> name,
      delay_seconds: 0,
      data: %{
        "machine" => room,
        "sid" => notice.sid,
        "kind" => Atom.to_string(notice.kind),
        "notice" => notice.id
      }
    ]
  end

  @doc """
  The machine room and omp session id (`nil` when it has none) a
  notification's data points at. Takes the atom keys a tap arrives with and
  string keys.
  """
  @spec target(map()) :: {:ok, String.t(), String.t() | nil} | :error
  def target(data) when is_map(data) do
    case {field(data, :machine), field(data, :sid)} do
      {room, sid} when is_binary(room) and (is_binary(sid) or is_nil(sid)) -> {:ok, room, sid}
      _ -> :error
    end
  end

  def target(_data), do: :error

  defp field(data, key), do: Map.get(data, key, Map.get(data, Atom.to_string(key)))

  defp title(title) when is_binary(title) and title != "", do: title
  defp title(_title), do: "omp"

  defp platform("android"), do: {:ok, :android}
  defp platform("ios"), do: {:ok, :ios}
  defp platform(_), do: :error
end
