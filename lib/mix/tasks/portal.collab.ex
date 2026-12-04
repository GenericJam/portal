defmodule Mix.Tasks.Portal.Collab do
  @shortdoc "Shows this Mac's shared omp sessions as QR codes for the phone"
  @moduledoc """
  Opens omp sessions running on this Mac in Portal on the phone, as
  remote sessions (`Portal.Collab`):

      mix portal.collab            # every shared session, one QR at a time
      mix portal.collab 2          # only the second one listed
      mix portal.collab --view     # view-only links: the phone can't prompt

  A session is shared once omp hosts a Collab room for it: run `/collab` in
  it, or set `collab.autoStart: control` in omp's settings so every
  interactive session shares itself as it starts. This task asks omp for the
  shared sessions (`omp collab list --json`), then for each one's link
  (`omp collab link <instanceId> --json`), and shows it as an
  `portal://collab?l=…` QR. The phone's camera opens it in Portal (or paste the
  link at [join a shared session by link]). Enter shows the next one.

  The QR is the session's secret: whoever scans a full link can prompt the
  agent on this Mac, with this Mac's tools. Show it only to your phone.

  `mix portal.collab.check` tests Portal's side of the protocol against
  this omp. Doesn't start the Portal application. Runs `omp` from the
  `PATH` (or `$PORTAL_OMP`).
  """
  use Mix.Task

  alias Mix.Portal.Omp
  alias Mix.Portal.QR
  alias Portal.Collab.Link

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [view: :boolean])
    hosts = Omp.hosts!()

    picked =
      case rest do
        [] -> hosts
        [n] -> [Omp.pick!(hosts, n)]
        _ -> Mix.raise("Usage: mix portal.collab [n] [--view]")
      end

    total = length(picked)

    for {{host, n}, i} <- Enum.with_index(picked, 1) do
      link = Omp.link!(host, opts[:view] == true)
      IO.write(IO.ANSI.clear() <> IO.ANSI.home())
      Mix.shell().info(intro(host, n, link))
      QR.print(Link.wrap(Link.format(link)), :m)
      next = if i < total, do: "for the next", else: "to finish"
      Mix.shell().prompt("Session #{i} of #{total}. Scan it, then press Enter #{next}.")
    end

    IO.write(IO.ANSI.clear() <> IO.ANSI.home())
  end

  defp intro(host, n, link) do
    name = host["sessionName"] || host["sessionId"] || "omp session"
    model = with %{"provider" => p, "id" => m} <- host["model"], do: "#{p}/#{m}"
    state = if host["busy"] == true, do: "working", else: "idle"

    access =
      if Link.writable?(link), do: "full control (prompts run on this Mac)", else: "view only"

    """
    #{n}. #{name}
       #{host["cwd"]} · #{model || "?"} · #{state}
       #{access} · relay #{Link.relay_host(link)}
    Scan with the phone's camera to open it in Portal:
    """
  end
end
