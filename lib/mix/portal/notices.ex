defmodule Mix.Portal.Notices do
  @moduledoc """
  What the Mac directory (`Mix.Portal.Host`) tells the paired phones about:
  a session's run finished (`:done`), a session waits for the user
  (`:input`), or the agent asked to notify (`:agent`).

  `:done` and `:input` come from `omp collab list`: `busy` going from true
  to false, `inputRequired` going from false to true, between two looks
  (`transitions/2`). `:agent` comes from the spool directory
  (`~/.config/portal/notify/`, `$PORTAL_NOTIFY_DIR` overrides it), where
  omp's `notify_phone` tool (`priv/omp/portal-notify.ts`) writes one JSON
  file per call: `%{"v" => 1, "sid", "cwd", "title", "message", "at"}`.
  `take/2` reads and deletes them.
  """

  @max_file 16_384
  @max_title 200
  @max_message 2_000
  @default_dir "~/.config/portal/notify"

  @type kind :: :done | :input | :agent
  @type states :: %{String.t() => %{busy: boolean(), input: boolean()}}
  @type spooled :: %{
          sid: String.t() | nil,
          cwd: String.t() | nil,
          title: String.t() | nil,
          message: String.t(),
          at: integer()
        }

  @doc "The spool directory: `$PORTAL_NOTIFY_DIR`, or `~/.config/portal/notify`."
  @spec spool_dir() :: String.t()
  def spool_dir, do: System.get_env("PORTAL_NOTIFY_DIR") || Path.expand(@default_dir)

  @doc """
  The events between the last look (`states`, `nil` for none) and the
  hosts of `omp collab list` now: `{[{kind, host}], states}`. A session
  seen for the first time, or gone, has none. A run that ended while the
  session waits for the user is no `:done`: it isn't finished.
  """
  @spec transitions(states() | nil, [map()]) :: {[{kind(), map()}], states()}
  def transitions(before, hosts) do
    now =
      for %{"sessionId" => sid} = host <- hosts, is_binary(sid), into: %{} do
        {sid, %{busy: host["busy"] == true, input: host["inputRequired"] == true}}
      end

    before = before || %{}

    events =
      Enum.flat_map(hosts, fn host ->
        sid = host["sessionId"]

        case is_binary(sid) && before[sid] && event(before[sid], now[sid]) do
          kind when kind in [:done, :input] -> [{kind, host}]
          _none -> []
        end
      end)

    {events, now}
  end

  defp event(%{input: false}, %{input: true}), do: :input
  defp event(%{busy: true}, %{busy: false, input: false}), do: :done
  defp event(_before, _now), do: nil

  @doc """
  Reads and deletes every `*.json` file in the spool directory `dir`: the
  notes written since `since` (ms), oldest first. A malformed file, one
  over #{div(@max_file, 1024)} KiB, or an older one, is deleted unread.
  Titles are cut to #{@max_title} characters, messages to #{@max_message}.
  """
  @spec take(String.t(), integer()) :: [spooled()]
  def take(dir, since) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&(String.ends_with?(&1, ".json") and not String.starts_with?(&1, ".")))
        |> Enum.flat_map(&take_file(Path.join(dir, &1)))
        |> Enum.filter(&(&1.at >= since))
        |> Enum.sort_by(& &1.at)

      {:error, _} ->
        []
    end
  end

  defp take_file(path) do
    note =
      with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_file <-
             File.lstat(path),
           {:ok, text} <- File.read(path),
           {:ok, %{"message" => message, "at" => at} = n}
           when is_binary(message) and is_integer(at) <- JSON.decode(text),
           message when message != "" <- clean(message, @max_message) do
        [
          %{
            sid: string(n["sid"], 128),
            cwd: string(n["cwd"], 1_024),
            title: string(n["title"], @max_title),
            message: message,
            at: at
          }
        ]
      else
        _ -> []
      end

    File.rm(path)
    note
  end

  defp string(text, max) when is_binary(text) do
    case clean(text, max) do
      "" -> nil
      text -> text
    end
  end

  defp string(_text, _max), do: nil

  @doc """
  `text` for a notification: valid UTF-8, no control or direction
  characters but line breaks, trimmed, at most `max` characters.
  """
  @spec clean(String.t(), pos_integer()) :: String.t()
  def clean(text, max) do
    text =
      text
      |> String.replace_invalid()
      |> String.replace(~r/[^\n\P{Cc}]|\p{Cf}/u, "")
      |> String.trim()

    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  @doc "The notification body of a session's `:done` or `:input` notice."
  @spec body(:done | :input) :: String.t()
  def body(:done), do: "finished"
  def body(:input), do: "needs you"

  @doc "A session's title for a notification: its name, else its folder, else `omp`."
  @spec title(String.t() | nil, String.t() | nil) :: String.t()
  def title(name, cwd) do
    cond do
      is_binary(name) and String.trim(name) != "" -> clean(name, @max_title)
      is_binary(cwd) and Path.basename(cwd) != "" -> clean(Path.basename(cwd), @max_title)
      true -> "omp"
    end
  end
end
