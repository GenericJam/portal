defmodule Mix.Portal.Sessions do
  @moduledoc """
  The omp sessions saved on this Mac, newest first, that the Mac directory
  (`Mix.Portal.Host`) offers the paired phones for resuming, and the
  folders they ran in, where a phone may start a new session.

  A session is a top-level file `<sessions dir>/<project>/<file>.jsonl` (a
  subagent's lives a level deeper, and is left out), read from its first
  #{div(65_536, 1024)} KiB: the title slot, the session header (`id`,
  `cwd`), and, for a session without a title, its first user message. A file
  that doesn't read as a session is left out.

  The sessions directory is `$PORTAL_OMP_SESSIONS`, or omp's
  `~/.omp/agent/sessions`.
  """

  alias Portal.Collab.Directory

  @head_bytes 65_536
  @max_title 120
  @max_folder_files 500

  @type entry :: %{
          sid: String.t(),
          title: String.t() | nil,
          cwd: String.t(),
          modified: integer()
        }

  @type folder :: %{path: String.t(), used: integer()}

  @typedoc "What each file read held, by path, with the mtime it was read at."
  @type cache :: %{optional(String.t()) => {integer(), entry() | nil}}

  @doc "The sessions directory: `$PORTAL_OMP_SESSIONS`, or `~/.omp/agent/sessions`."
  @spec dir() :: String.t()
  def dir, do: System.get_env("PORTAL_OMP_SESSIONS") || Path.expand("~/.omp/agent/sessions")

  @doc """
  The `n` newest sessions (by the file's mtime) whose id isn't in
  `exclude`, and the `m` folders of the newest sessions, shared or not
  (`%{path, used}`: distinct `cwd`s that are still directories, `used` the
  newest mtime in ms, newest first). Folders are looked for in the newest
  #{@max_folder_files} files at most. `modified` is the mtime in ms. A file
  is read again only when its mtime changed since `cache`; the cache
  returned holds only the files looked at, so it stays small.
  """
  @spec newest(non_neg_integer(), non_neg_integer(), MapSet.t(String.t()), cache()) ::
          {[entry()], [folder()], cache()}
  def newest(n, m, exclude, cache \\ %{}) do
    acc = %{entries: [], count: 0, folders: [], folder_count: 0, cwds: MapSet.new(), seen: %{}}

    dir()
    |> files()
    |> Enum.sort_by(fn {_path, mtime} -> mtime end, :desc)
    |> Enum.reduce_while(acc, fn {path, mtime}, acc ->
      entry =
        case cache do
          %{^path => {^mtime, entry}} -> entry
          _ -> read(path, mtime)
        end

      acc = %{acc | seen: Map.put(acc.seen, path, {mtime, entry})}
      acc = if entry, do: acc |> take_entry(entry, n, exclude) |> take_folder(entry, m), else: acc

      folders_done? = acc.folder_count >= m or map_size(acc.seen) >= @max_folder_files

      if acc.count >= n and folders_done?,
        do: {:halt, acc},
        else: {:cont, acc}
    end)
    |> then(&{Enum.reverse(&1.entries), Enum.reverse(&1.folders), &1.seen})
  end

  defp take_entry(acc, entry, n, exclude) do
    if acc.count >= n or MapSet.member?(exclude, entry.sid),
      do: acc,
      else: %{acc | entries: [entry | acc.entries], count: acc.count + 1}
  end

  # Each folder is looked at once: a folder that is gone isn't offered.
  defp take_folder(acc, %{cwd: cwd, modified: modified}, m) do
    cond do
      acc.folder_count >= m or MapSet.member?(acc.cwds, cwd) ->
        acc

      File.dir?(cwd) ->
        %{
          acc
          | cwds: MapSet.put(acc.cwds, cwd),
            folders: [%{path: cwd, used: modified} | acc.folders],
            folder_count: acc.folder_count + 1
        }

      true ->
        %{acc | cwds: MapSet.put(acc.cwds, cwd)}
    end
  end

  @doc """
  True when a session file for the id `sid` (`Portal.Collab.Directory.sid?/1`)
  is saved here: omp names it `<time>_<sid>.jsonl`.
  """
  @spec known?(String.t()) :: boolean()
  def known?(sid) do
    true = Directory.sid?(sid)
    Path.wildcard(Path.join([dir(), "*", "*_#{sid}.jsonl"]), match_dot: true) != []
  end

  # A missing sessions directory lists nothing.
  defp files(root) do
    for {:ok, projects} <- [File.ls(root)],
        project <- projects,
        dir = Path.join(root, project),
        {:ok, names} <- [File.ls(dir)],
        name <- names,
        String.ends_with?(name, ".jsonl"),
        path = Path.join(dir, name),
        {:ok, %File.Stat{type: :regular, mtime: mtime}} <- [File.stat(path, time: :posix)],
        do: {path, mtime}
  end

  defp read(path, mtime) do
    case File.open(path, [:read, :binary], &IO.binread(&1, @head_bytes)) do
      {:ok, head} when is_binary(head) ->
        head |> String.split("\n") |> header() |> entry(mtime * 1000)

      _ ->
        nil
    end
  end

  # The title slot comes first, then the session header, then entries: stop
  # at the header when the slot had a title, else at the first user message.
  defp header(lines) do
    Enum.reduce_while(lines, %{}, fn line, acc ->
      acc =
        case JSON.decode(line) do
          {:ok, %{"type" => "title", "title" => title}} when is_binary(title) ->
            Map.put(acc, :title, one_line(title))

          {:ok, %{"type" => "session", "id" => id, "cwd" => cwd}}
          when is_binary(id) and is_binary(cwd) ->
            Map.merge(acc, %{sid: id, cwd: cwd})

          {:ok, %{"type" => "message", "message" => %{"role" => "user", "content" => content}}} ->
            Map.put_new(acc, :first, content |> text() |> one_line())

          _ ->
            acc
        end

      if Map.has_key?(acc, :sid) and (acc[:title] != nil or acc[:first] != nil),
        do: {:halt, acc},
        else: {:cont, acc}
    end)
  end

  defp entry(%{sid: sid, cwd: cwd} = h, modified) do
    if Directory.sid?(sid),
      do: %{sid: sid, title: h[:title] || h[:first], cwd: cwd, modified: modified}
  end

  defp entry(_header, _modified), do: nil

  defp text(content) when is_binary(content), do: content

  defp text(content) when is_list(content) do
    Enum.find_value(content, "", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      _ -> nil
    end)
  end

  defp text(_content), do: ""

  # The first non-blank line, bounded; nil when there is none.
  defp one_line(text) do
    line =
      text
      |> String.split("\n")
      |> Enum.find("", &(String.trim(&1) != ""))
      |> String.trim()

    cond do
      line == "" -> nil
      String.length(line) > @max_title -> String.slice(line, 0, @max_title - 1) <> "…"
      true -> line
    end
  end
end
