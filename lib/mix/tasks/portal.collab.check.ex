defmodule Mix.Tasks.Portal.Collab.Check do
  @shortdoc "Checks Portal's Collab guest against the omp on this Mac"
  @moduledoc """
  Joins a shared omp session on this Mac as a view-only guest, the way the
  phone does, and reports what Portal makes of it:

      mix portal.collab.check      # the first shared session
      mix portal.collab.check 2    # the second one

  It connects through the session's relay (`Portal.Collab.Socket`), says
  hello with Portal's protocol version, loads the snapshot, translates each
  entry (`Portal.Collab.Translate`) and listens to live frames for a few
  seconds. It prints the omp version, the protocol the host accepted, the
  entry and frame types seen, and the ones Portal doesn't show. Exits
  non-zero when the host refuses the guest or the snapshot doesn't load.

  The protocol is not a published, stable API and omp releases often: run
  this after updating omp. It joins as a view-only guest, so the host's
  participants list shows it for those seconds; nothing is sent to the agent.

  Doesn't start the Portal application.
  """
  use Mix.Task

  alias Mix.Portal.Omp
  alias Portal.Collab.Socket
  alias Portal.Collab.Translate
  alias Portal.Collab.Wire

  @join_timeout 30_000
  @listen_ms 5_000

  @impl Mix.Task
  def run(args) do
    {host, n} =
      case args do
        [] -> hd(Omp.hosts!())
        [n] -> Omp.pick!(Omp.hosts!(), n)
        _ -> Mix.raise("Usage: mix portal.collab.check [n]")
      end

    link = Omp.link!(host, true)
    {:ok, _} = Application.ensure_all_started([:ssl, :websockex])
    _ = :public_key.cacerts_load()

    Mix.shell().info("#{n}. #{host["sessionName"]} (#{omp_version()}), protocol #{Wire.proto()}")
    {:ok, socket} = Socket.start_link(link.ws_url, link.key, self())

    try do
      report(join(socket))
    after
      Socket.close(socket)
    end
  end

  defp join(socket) do
    receive do
      {:collab_socket, ^socket, :open} ->
        Socket.send_frame(socket, Wire.hello("Portal check", nil))
        loading(socket, nil, [])

      {:collab_socket, ^socket, {:closed, reason, false}} ->
        Mix.raise("Couldn't join: #{reason}")
    after
      @join_timeout -> Mix.raise("The relay didn't answer in #{div(@join_timeout, 1000)} s.")
    end
  end

  defp loading(socket, welcome, entries) do
    receive do
      {:collab_socket, ^socket, {:frame, %{"t" => "welcome"} = w}} ->
        if w["entryCount"] in [0, nil],
          do: listening(socket, w, [], %{}),
          else: loading(socket, w, [])

      {:collab_socket, ^socket, {:frame, %{"t" => "snapshot-chunk"} = c}} ->
        all = entries ++ List.wrap(c["entries"])

        if c["final"] == true or length(all) >= (welcome["entryCount"] || 0),
          do: listening(socket, welcome, all, %{}),
          else: loading(socket, welcome, all)

      {:collab_socket, ^socket, {:frame, %{"t" => "error", "message" => m}}} ->
        Mix.raise("The host refused the guest: #{m}")

      {:collab_socket, ^socket, {:closed, reason, false}} ->
        Mix.raise("The connection ended: #{reason}")

      {:collab_socket, ^socket, _other} ->
        loading(socket, welcome, entries)
    after
      @join_timeout -> Mix.raise("The snapshot didn't load in #{div(@join_timeout, 1000)} s.")
    end
  end

  defp listening(socket, welcome, entries, frames) do
    deadline = System.monotonic_time(:millisecond) + @listen_ms
    {welcome, entries, listen(socket, deadline, frames)}
  end

  defp listen(socket, deadline, frames) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:collab_socket, ^socket, {:frame, %{"t" => t} = f}} ->
        key = if t == "event", do: "event:" <> (get_in(f, ["event", "type"]) || "?"), else: t
        listen(socket, deadline, Map.update(frames, key, 1, &(&1 + 1)))

      {:collab_socket, ^socket, _other} ->
        listen(socket, deadline, frames)
    after
      left -> frames
    end
  end

  defp report({welcome, entries, frames}) do
    {shown, hidden} = Enum.split_with(entries, &Translate.entry/1)

    Mix.shell().info("""
    welcome: proto #{welcome["proto"]}, #{welcome["entryCount"]} entries, read-only #{welcome["readOnly"] == true}
    snapshot: #{length(entries)} entries, #{length(shown)} shown
      shown:  #{counts(shown)}
      hidden: #{counts(hidden)}
    live frames in #{div(@listen_ms, 1000)} s: #{counts_of(frames)}
    """)

    if length(entries) != welcome["entryCount"],
      do:
        Mix.raise(
          "The snapshot had #{length(entries)} entries, the welcome promised #{welcome["entryCount"]}."
        )
  end

  defp counts([]), do: "none"

  defp counts(entries) do
    entries
    |> Enum.frequencies_by(fn e -> e["type"] <> sub(e) end)
    |> counts_of()
  end

  defp sub(%{"message" => %{"role" => role}}), do: ":" <> role
  defp sub(%{"customType" => type}), do: ":" <> type
  defp sub(_entry), do: ""

  defp counts_of(map) when map_size(map) == 0, do: "none"

  defp counts_of(map),
    do:
      map
      |> Enum.sort_by(fn {_, n} -> -n end)
      |> Enum.map_join(", ", fn {k, n} -> "#{k} #{n}" end)

  defp omp_version do
    case System.cmd(System.get_env("PORTAL_OMP") || "omp", ["--version"], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> "omp version unknown"
    end
  rescue
    _ -> "omp version unknown"
  end
end
