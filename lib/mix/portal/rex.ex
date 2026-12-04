defmodule Mix.Portal.Rex do
  @moduledoc """
  Starts a saved omp session again on this Mac, or a new one, in Rex, for
  the Mac directory (`Mix.Portal.Host`), when a paired phone asks.

  The session opens in a new tab of the Rex session labelled
  `portal` (made when there is none), without taking the focus: the
  tab runs `omp --resume <id> --config <overlay>` (`resume/2`), or
  `omp --session-id <id> --config <overlay> [-- <first message>]`
  (`new_session/2`), in the session's directory, with the login shell's
  interactive environment (`~/.zshrc`), as a tab opened by hand does. Each
  word goes to rex as its own argument, never through a shell on this side.
  The overlay sets `collab.autoStart: control` for that omp only, so it
  shares itself and `omp collab list` lists it, and loads the
  `notify_phone` tool (this app's `priv/omp/portal-notify.ts`), so
  the agent can notify the phone. omp adds an overlay's `extensions` to
  the user's own. It stays a normal Rex tab: on the Mac, the session is
  there to pick up.

  Runs `rex` from the `PATH`, or `$PORTAL_REX`; the tab runs `omp`, or
  `$PORTAL_OMP`. Never starts a Rex server: without one, it says so.
  `resume/2` and `new_session/2` never raise.
  """

  @session_label "portal"
  @max_label 40
  # An error sentence quotes at most this much of rex's output.
  @max_output 300

  @doc """
  Opens the session `entry` (`Mix.Portal.Sessions`: `sid`, `cwd`,
  `title`) in Rex, writing the omp overlay to the file `overlay` first.
  """
  @spec resume(%{sid: String.t(), cwd: String.t(), title: String.t() | nil}, String.t()) ::
          :ok | {:error, String.t()}
  def resume(%{sid: sid, cwd: cwd} = entry, overlay),
    do: open_tab(label(entry), cwd, ["--resume", sid, "--config", overlay], overlay)

  @doc """
  Starts a new omp session under the id `sid` in `cwd` in Rex, with `text`
  as its first message when it isn't empty, writing the omp overlay to the
  file `overlay` first. The message comes after omp's `--`, so omp takes it
  as text even when it starts with `@` (a file to read otherwise) or `-`
  (an option otherwise).
  """
  @spec new_session(%{sid: String.t(), cwd: String.t(), text: String.t()}, String.t()) ::
          :ok | {:error, String.t()}
  def new_session(%{sid: sid, cwd: cwd, text: text}, overlay) do
    message = if String.trim(text) == "", do: [], else: ["--", text]
    args = ["--session-id", sid, "--config", overlay | message]
    open_tab(label(%{title: text, cwd: cwd}), cwd, args, overlay)
  end

  defp open_tab(label, cwd, omp_args, overlay) do
    command = [System.get_env("PORTAL_OMP") || "omp" | omp_args]

    with :ok <- write_overlay(overlay),
         {:ok, session} <- portal_session() do
      args =
        case session do
          nil -> ["new", @session_label, "--window=" <> label]
          id -> ["window", "new", "-s", id, label, "--focus=false"]
        end

      case run(args ++ ["--cwd", cwd, "--interactive", "--json", "--" | command]) do
        {:ok, _created} -> :ok
        {:error, sentence} -> {:error, sentence}
      end
    end
  end

  # The Rex session the resumed sessions open in: its id, or nil when there
  # is none yet.
  defp portal_session do
    case run(["ls", "--json"]) do
      {:ok, %{"sessions" => sessions}} when is_list(sessions) ->
        {:ok,
         Enum.find_value(sessions, fn
           %{"label" => @session_label, "session_id" => id} when is_binary(id) -> id
           _ -> nil
         end)}

      {:ok, _other} ->
        {:error, "rex ls said something unexpected."}

      {:error, sentence} ->
        {:error, sentence}
    end
  end

  # The tab's name: the session's title (a new one's first message), else
  # its folder. It is a word on rex's command line, so it never starts with
  # a dash, and it is short. Only its first line counts.
  defp label(%{title: title, cwd: cwd}) do
    title =
      if is_binary(title), do: title |> String.trim() |> String.split("\n") |> hd(), else: ""

    text = if title != "", do: title, else: Path.basename(cwd)

    text =
      text
      |> String.replace(~r/[\p{Cc}\p{Cf}]/u, " ")
      |> String.trim_leading("-")
      |> String.trim()

    cond do
      text == "" -> "omp"
      String.length(text) > @max_label -> String.slice(text, 0, @max_label - 1) <> "…"
      true -> text
    end
  end

  defp write_overlay(path) do
    overlay = overlay()

    with false <- File.read(path) == {:ok, overlay},
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, overlay) do
      :ok
    else
      true -> :ok
      {:error, reason} -> {:error, "Can't write #{path}: #{:file.format_error(reason)}."}
    end
  end

  @doc "The omp overlay the sessions started from Portal run with."
  @spec overlay() :: String.t()
  def overlay do
    extension = Application.app_dir(:portal, "priv/omp/portal-notify.ts")
    "collab:\n  autoStart: control\nextensions:\n  - #{JSON.encode!(extension)}\n"
  end

  defp run(args) do
    cmd = System.get_env("PORTAL_REX") || "rex"
    name = "rex " <> Enum.join(Enum.take_while(args, &(not String.starts_with?(&1, "-"))), " ")

    with path when is_binary(path) <- System.find_executable(cmd),
         {out, 0} <- System.cmd(path, ["--autostart=false" | args], stderr_to_stdout: true),
         {:ok, json} <- JSON.decode(out) do
      {:ok, json}
    else
      nil -> {:error, "rex isn't on the Mac's PATH (or set $PORTAL_REX to it)."}
      {out, code} when is_integer(code) -> {:error, "#{name} failed (#{code}):\n#{excerpt(out)}"}
      {:error, _} -> {:error, "#{name} didn't answer JSON."}
    end
  rescue
    e in ErlangError -> {:error, "Couldn't run rex: #{Exception.message(e)}"}
  end

  defp excerpt(out) do
    out = String.trim(out)
    if String.length(out) > @max_output, do: String.slice(out, 0, @max_output) <> "…", else: out
  end
end
