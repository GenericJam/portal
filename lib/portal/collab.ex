defmodule Portal.Collab do
  @moduledoc """
  Remote omp sessions: Portal as a guest in omp's Collab rooms, so the
  phone is a terminal for omp sessions running on a computer.

  On the computer, omp shares a session with `/collab` (or every session,
  with `collab.autoStart: control`) and prints a link and a QR;
  `mix portal.collab` prints one `portal://collab` QR per live session
  that the phone's camera opens in Portal. Portal joins through the same
  encrypted relay omp's browser client uses (`wss://my.omp.sh` unless the
  link names another); the relay never sees the room key.

  A remote session is a view of a computer elsewhere. The agent, its model,
  tools and files are the host's; the phone sends prompts and interrupts and
  answers the host's questions. Its transcript is never stored on the
  phone, only its link and labels are (`Portal.Collab.Store`).

  One `Portal.Collab.Session` runs per room, under
  `Portal.Collab.Sessions`, registered by room id. The directories of the
  paired machines (`Portal.Collab.MacDirectory`, `Portal.Collab.Macs`) run
  under `Portal.Collab.MacDirectories` while a screen that lists them shows.
  """

  alias Portal.Collab.Link
  alias Portal.Collab.Session
  alias Portal.Collab.Store

  @registry Portal.Collab.Registry
  @sessions Portal.Collab.Sessions

  @doc """
  Starts the registry and the supervisors of the sessions and the Mac
  directories (`Portal.App` at boot; tests with
  `start_supervised!(Portal.Collab)`).
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(_opts \\ []) do
    children = [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @sessions, strategy: :one_for_one},
      {DynamicSupervisor, name: Portal.Collab.MacDirectories, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_all, name: Portal.Collab.Supervisor)
  end

  @doc false
  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  @doc """
  Joins the room of `link` (an `Portal.Collab.Link`, or text any omp form
  or `portal://collab` holds). Reuses the session already running for that
  room. The link is kept for the sessions menu once the host welcomes it.

  Options go to `Portal.Collab.Session.start_link/1`. With `machine:
  %{room: directory room id, name: machine name}` (and optionally `sid:`,
  omp's session id) the record remembers the paired machine the session
  runs on, also when the session was already running.
  """
  @spec join(Link.t() | String.t(), keyword()) :: {:ok, pid()} | {:error, String.t()}
  def join(link, opts \\ [])

  def join(text, opts) when is_binary(text) do
    case Link.from_text(text) do
      {:ok, link} -> join(link, opts)
      {:error, sentence} -> {:error, sentence}
      :not_collab -> {:error, "That isn't an omp collab link."}
    end
  end

  # The running session is kept only when it is still live and has this very
  # link: one that ended is replaced (joining again means trying again), and
  # so is one with another link for the room (a control link scanned after a
  # view-only one).
  def join(%Link{} = link, opts) do
    case Registry.lookup(@registry, link.room_id) do
      [{pid, _}] ->
        if Session.info(pid).phase != :ended and Session.same_link?(pid, link) do
          rejoin(pid, opts)
        else
          _ = DynamicSupervisor.terminate_child(@sessions, pid)
          start(link, opts)
        end

      [] ->
        start(link, opts)
    end
  end

  defp rejoin(pid, opts) do
    if opts[:machine], do: Session.set_machine(pid, opts[:machine])
    {:ok, pid}
  end

  defp start(link, opts) do
    spec =
      {Session,
       Keyword.merge(opts, link: link, register: {:via, Registry, {@registry, link.room_id}})}

    case DynamicSupervisor.start_child(@sessions, spec) do
      {:ok, pid} ->
        {:ok, pid}

      # The ended one's name is freed once the registry sees it exit.
      {:error, {:already_started, pid}} ->
        if Process.alive?(pid), do: {:ok, pid}, else: start(link, opts)

      {:error, reason} ->
        {:error, "Couldn't start the remote session: #{inspect(reason)}"}
    end
  end

  @doc "Joins a room this phone knows (`Portal.Collab.Store`) by its id."
  @spec open(String.t()) :: {:ok, pid()} | {:error, String.t()}
  def open(room) do
    case Store.get(room) do
      %{"link" => link} -> join(link)
      nil -> {:error, "This phone doesn't know that remote session any more."}
    end
  end

  @doc """
  The remote sessions this phone knows, most recently seen first, without
  their links, each with `"live"`: whether it is joined now, and
  `"machine_room"` and `"machine"`: the paired machine it runs on (the
  directory room id and the machine's name), `nil` when it was joined by a
  link.
  """
  @spec list() :: [map()]
  def list do
    for r <- Store.list() do
      r
      |> Map.delete("link")
      |> Map.put("live", running?(r["room"]))
      |> Map.put_new("machine_room", nil)
      |> Map.put_new("machine", nil)
    end
  end

  @doc """
  `list/0` grouped by machine: `{%{room:, name:}, records}` for each paired
  machine, by name, then `{nil, records}` for the sessions joined by a link.
  The records in a group are sorted by title, untitled last. A machine's
  name is the one its newest record holds.
  """
  @spec list_by_machine() :: [{%{room: String.t(), name: String.t() | nil} | nil, [map()]}]
  def list_by_machine do
    list()
    |> Enum.group_by(& &1["machine_room"])
    |> Enum.map(fn
      {nil, records} ->
        {nil, sort_by_title(records)}

      {room, [newest | _] = records} ->
        {%{room: room, name: newest["machine"]}, sort_by_title(records)}
    end)
    |> Enum.sort_by(fn
      {nil, _} -> {1, "", ""}
      {%{room: room, name: name}, _} -> {0, String.downcase(name || ""), room}
    end)
  end

  defp sort_by_title(records) do
    Enum.sort_by(records, fn r ->
      case r["title"] do
        title when is_binary(title) -> {0, String.downcase(title), r["room"]}
        _ -> {1, "", r["room"]}
      end
    end)
  end

  @doc "Leaves the room (if joined) and forgets its link."
  @spec forget(String.t()) :: :ok
  def forget(room) do
    with [{pid, _}] <- Registry.lookup(@registry, room),
         do: DynamicSupervisor.terminate_child(@sessions, pid)

    _ = Store.delete(room)
    :ok
  end

  defp running?(room),
    do: Process.whereis(@registry) != nil and Registry.lookup(@registry, room) != []
end
