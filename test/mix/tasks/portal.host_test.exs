defmodule Mix.Tasks.Portal.HostTest do
  # async: false: the environment is global.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Portal.Host, as: HostTask

  @moduletag :tmp_dir

  setup do
    saved =
      Map.new(
        ["PORTAL_HOST_CONFIG", "PORTAL_OMP", "PORTAL_RELAY", "PORTAL_RELAY_FALLBACK"],
        &{&1, System.get_env(&1)}
      )

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)
  end

  test "the launch agent runs mix portal.host from the checkout, at login and again if it fails",
       %{tmp_dir: tmp} do
    System.put_env("PORTAL_HOST_CONFIG", "/Users/k/pairings/home & lab.json")
    System.put_env("PORTAL_OMP", "/opt/omp/bin/omp")

    xml =
      HostTask.plist(%{
        mix: "/opt/mise/bin/mix",
        dir: "/Users/k/code/operator & co",
        env: HostTask.agent_env(),
        log: "/Users/k/Library/Logs/portal-host.log"
      })

    plist =
      case System.find_executable("plutil") do
        nil ->
          flunk("plutil (macOS) reads the plist")

        plutil ->
          path = Path.join(tmp, "agent.plist")
          File.write!(path, xml)
          {json, 0} = System.cmd(plutil, ["-convert", "json", "-o", "-", path])
          JSON.decode!(json)
      end

    path = System.get_env("PATH")

    assert %{
             "Label" => "com.genericjam.portal.host",
             "ProgramArguments" => ["/opt/mise/bin/mix", "portal.host"],
             "WorkingDirectory" => "/Users/k/code/operator & co",
             # The run at login serves the same pairing with the same omp.
             "EnvironmentVariables" => %{
               "PATH" => ^path,
               "MIX_ENV" => "dev",
               "PORTAL_HOST_CONFIG" => "/Users/k/pairings/home & lab.json",
               "PORTAL_OMP" => "/opt/omp/bin/omp"
             },
             "RunAtLoad" => true,
             # Restarted after a failure, not after a clean exit (another host
             # serves the room): no restart loop.
             "KeepAlive" => %{"SuccessfulExit" => false},
             "StandardOutPath" => "/Users/k/Library/Logs/portal-host.log",
             "StandardErrorPath" => "/Users/k/Library/Logs/portal-host.log"
           } = plist
  end

  test "the launch agent keeps the relay settings of this shell, when set" do
    System.delete_env("PORTAL_RELAY")
    System.delete_env("PORTAL_RELAY_FALLBACK")
    refute Map.has_key?(HostTask.agent_env(), "PORTAL_RELAY")

    System.put_env("PORTAL_RELAY", "wss://relay.yourdomain")
    System.put_env("PORTAL_RELAY_FALLBACK", "wss://backup.example")

    assert %{
             "PORTAL_RELAY" => "wss://relay.yourdomain",
             "PORTAL_RELAY_FALLBACK" => "wss://backup.example"
           } = HostTask.agent_env()
  end
end
