defmodule Mix.Tasks.Portal.Host do
  @shortdoc "Serves this Mac's shared omp sessions to the paired phones"
  @moduledoc """
  Runs the Mac directory host (`Mix.Portal.Host`): the paired phones (see
  `mix portal.pair`) list this Mac's shared omp sessions and join one with
  a tap while it runs. They also list its newest saved omp sessions: a tap
  starts one in a new tab of the Rex session `portal`, sharing itself,
  and the phone joins it (Rex must be running on the Mac).

      mix portal.host              # in this terminal, until Ctrl-C
      mix portal.host --install    # at login, in the background (launchd)
      mix portal.host --uninstall  # not at login any more

  `--install` writes the launch agent
  `~/Library/LaunchAgents/com.genericjam.portal.host.plist`, which runs
  `mix portal.host` from this checkout (and again if it stops), with the
  current `PATH`, and loads it. Its output goes to
  `~/Library/Logs/portal-host.log`. Install again after moving the
  checkout or changing the `PATH` that finds `mix`, `elixir`, `omp` and
  `rex`.
  """
  use Mix.Task

  alias Mix.Portal.Host
  alias Portal.Collab.Link

  @label "com.genericjam.portal.host"

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [install: :boolean, uninstall: :boolean])

    cond do
      rest != [] or (opts[:install] && opts[:uninstall]) ->
        Mix.raise("Usage: mix portal.host [--install | --uninstall]")

      opts[:install] ->
        install()

      opts[:uninstall] ->
        uninstall()

      true ->
        serve()
    end
  end

  defp serve do
    config = config!()
    relay_note(config)
    {:ok, _} = Application.ensure_all_started([:logger, :ssl, :websockex])
    _ = :public_key.cacerts_load()
    Process.flag(:trap_exit, true)

    # Loaded by the host itself, so it follows mix portal.pair --new.
    host =
      case Host.start_link() do
        {:ok, host} -> host
        {:error, reason} -> Mix.raise("The Mac directory didn't start: #{describe(reason)}")
      end

    Mix.shell().info(
      "Serving #{config.name}'s shared omp sessions to its paired phones (Ctrl-C twice to stop)."
    )

    receive do
      # Another host serves the room: a clean exit, so launchd doesn't
      # restart this one (KeepAlive restarts only a failed run).
      {:EXIT, ^host, {:shutdown, {:refused, reason}}} ->
        Mix.shell().error("The Mac directory stopped: #{reason}.")

      {:EXIT, ^host, reason} ->
        Mix.raise("The Mac directory stopped: #{describe(reason)}")
    end
  end

  # The pairing decides the relay: the environment only makes the next
  # pairing. A different one there is likely a forgotten mix portal.pair.
  defp relay_note(config) do
    with value when is_binary(value) <- System.get_env("PORTAL_RELAY"),
         {:ok, relay} <- Link.relay_url(value),
         current when current != relay <- Link.relay(config.link) do
      Mix.shell().error(
        "PORTAL_RELAY is #{relay}, but this Mac's pairing is on #{current}. " <>
          "Run mix portal.pair to move it there (phones then pair again)."
      )
    end
  end

  defp describe({:shutdown, reason}) when is_binary(reason), do: reason
  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)

  defp config! do
    case Host.load_config() do
      {:ok, config} -> config
      {:error, :missing} -> Mix.raise("This Mac isn't paired yet: run mix portal.pair first.")
      {:error, sentence} -> Mix.raise(sentence)
    end
  end

  defp install do
    config!()
    mix = System.find_executable("mix") || Mix.raise("mix isn't on the PATH.")
    plist_path = plist_path()
    log = Path.expand("~/Library/Logs/portal-host.log")
    File.mkdir_p!(Path.dirname(plist_path))
    File.mkdir_p!(Path.dirname(log))

    File.write!(
      plist_path,
      plist(%{
        mix: mix,
        dir: Path.dirname(Mix.Project.project_file()),
        env: agent_env(),
        log: log
      })
    )

    # A launch agent already loaded is replaced.
    launchctl(["bootout", "gui/#{uid()}/#{@label}"])

    case launchctl(["bootstrap", "gui/#{uid()}", plist_path]) do
      {_out, 0} ->
        Mix.shell().info("""
        Installed: the Mac directory runs now and at every login.
        Its log: #{log}
        """)

      {out, code} ->
        Mix.raise("launchctl bootstrap failed (#{code}):\n#{out}")
    end
  end

  @doc """
  The launch agent's environment: this shell's `PATH`, `MIX_ENV=dev`, and
  the config, omp and rex this run uses (`PORTAL_HOST_CONFIG`, resolved,
  and `PORTAL_OMP`, `PORTAL_REX`, `PORTAL_PUSH_DIR`, `PORTAL_NOTIFY_DIR`,
  `PORTAL_RELAY` and `PORTAL_RELAY_FALLBACK` when set), so the run at
  login serves the same pairing.
  """
  @spec agent_env() :: %{String.t() => String.t()}
  def agent_env do
    env = %{
      "PATH" => System.get_env("PATH", ""),
      "MIX_ENV" => "dev",
      "PORTAL_HOST_CONFIG" => Host.config_path()
    }

    for name <- [
          "PORTAL_OMP",
          "PORTAL_REX",
          "PORTAL_PUSH_DIR",
          "PORTAL_NOTIFY_DIR",
          "PORTAL_RELAY",
          "PORTAL_RELAY_FALLBACK"
        ],
        value = System.get_env(name),
        value != nil,
        into: env,
        do: {name, value}
  end

  defp uninstall do
    {out, code} = launchctl(["bootout", "gui/#{uid()}/#{@label}"])
    File.rm(plist_path())

    stopped =
      if code == 0,
        do: "Stopped it.",
        else: "It wasn't loaded (launchctl: #{String.trim(out)})."

    Mix.shell().info("Uninstalled: the Mac directory doesn't run at login any more. #{stopped}")
  end

  defp plist_path, do: Path.expand("~/Library/LaunchAgents/#{@label}.plist")

  defp launchctl(args), do: System.cmd("launchctl", args, stderr_to_stdout: true)

  defp uid do
    {out, 0} = System.cmd("id", ["-u"])
    String.trim(out)
  end

  @doc """
  The launch agent's plist: `mix` (its absolute path) `portal.host` run
  in `dir` with the environment `env`, at load and again when it fails, its
  output appended to `log`.
  """
  @spec plist(%{
          mix: String.t(),
          dir: String.t(),
          env: %{String.t() => String.t()},
          log: String.t()
        }) :: String.t()
  def plist(%{mix: mix, dir: dir, env: env, log: log}) do
    vars =
      env
      |> Enum.sort()
      |> Enum.map_join("\n", fn {k, v} ->
        "    <key>#{xml(k)}</key>\n    <string>#{xml(v)}</string>"
      end)

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key>
      <string>#{@label}</string>
      <key>ProgramArguments</key>
      <array>
        <string>#{xml(mix)}</string>
        <string>portal.host</string>
      </array>
      <key>WorkingDirectory</key>
      <string>#{xml(dir)}</string>
      <key>EnvironmentVariables</key>
      <dict>
    #{vars}
      </dict>
      <key>RunAtLoad</key>
      <true/>
      <key>KeepAlive</key>
      <dict>
        <key>SuccessfulExit</key>
        <false/>
      </dict>
      <key>StandardOutPath</key>
      <string>#{xml(log)}</string>
      <key>StandardErrorPath</key>
      <string>#{xml(log)}</string>
    </dict>
    </plist>
    """
  end

  defp xml(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end
end
