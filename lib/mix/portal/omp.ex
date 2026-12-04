defmodule Mix.Portal.Omp do
  @moduledoc """
  Asks the omp on this Mac about its shared (Collab) sessions, for the
  `mix portal.collab*` tasks and the Mac directory (`Mix.Portal.Host`):
  `omp collab list --json`, `omp collab link <instanceId> --json`, and
  which saved sessions a running omp holds (`omp session lease --json`).
  Runs `omp` from the `PATH`, or `$PORTAL_OMP`.

  `list/0`, `link/2` and `lease/1` never raise: a missing omp, a failed
  command or an answer that isn't the expected JSON is `{:error, sentence}`.
  """

  alias Portal.Collab.Link

  # An error sentence quotes at most this much of omp's output.
  @max_output 300

  @doc "The shared sessions: each a host object of `omp collab list --json`."
  @spec list() :: {:ok, [map()]} | {:error, String.t()}
  def list do
    case run(["collab", "list", "--json"]) do
      {:ok, %{"hosts" => hosts}} when is_list(hosts) -> {:ok, Enum.filter(hosts, &is_map/1)}
      {:ok, _other} -> {:error, "omp collab list said something unexpected."}
      {:error, sentence} -> {:error, sentence}
    end
  end

  @doc "The host's link, full or (`view?`) view-only, parsed."
  @spec link(map(), boolean()) :: {:ok, Link.t()} | {:error, String.t()}
  def link(%{"instanceId" => id}, view?) when is_binary(id) do
    args = ["collab", "link", id, "--json"] ++ if(view?, do: ["--view"], else: [])

    case run(args) do
      {:ok, %{"url" => url}} when is_binary(url) ->
        case Link.parse(url) do
          {:ok, link} -> {:ok, link}
          {:error, sentence} -> {:error, "omp's link didn't parse: #{sentence}"}
        end

      {:ok, _other} ->
        {:error, "omp collab link said something unexpected."}

      {:error, sentence} ->
        {:error, sentence}
    end
  end

  def link(_host, _view?), do: {:error, "omp listed a session without an instanceId."}

  @doc "Which of the session ids `sids` a running omp holds (has open)."
  @spec lease([String.t()]) :: {:ok, MapSet.t(String.t())} | {:error, String.t()}
  def lease([]), do: {:ok, MapSet.new()}

  def lease(sids) when is_list(sids) do
    case run(["session", "lease", "--json", "--" | sids]) do
      {:ok, %{"held" => held}} when is_list(held) -> {:ok, MapSet.new(held)}
      {:ok, _other} -> {:error, "omp session lease said something unexpected."}
      {:error, sentence} -> {:error, sentence}
    end
  end

  @doc "The shared sessions, numbered from 1: `[{host, n}]`. Raises when there are none."
  @spec hosts!() :: [{map(), pos_integer()}]
  def hosts! do
    case list() do
      {:ok, [_ | _] = hosts} ->
        Enum.with_index(hosts, 1)

      {:ok, []} ->
        Mix.raise("""
        No omp session on this Mac is shared. In omp, run /collab, or set
        collab.autoStart: control so every session shares itself.
        """)

      {:error, sentence} ->
        Mix.raise(sentence)
    end
  end

  @doc "The session numbered `n` (a string from the command line)."
  @spec pick!([{map(), pos_integer()}], String.t()) :: {map(), pos_integer()}
  def pick!(hosts, n) do
    case Integer.parse(n) do
      {i, ""} when i >= 1 and i <= length(hosts) -> Enum.at(hosts, i - 1)
      _ -> Mix.raise("Pick a session from 1 to #{length(hosts)}.")
    end
  end

  @doc "`link/2`, raising on an error."
  @spec link!(map(), boolean()) :: Link.t()
  def link!(host, view?) do
    case link(host, view?) do
      {:ok, link} -> link
      {:error, sentence} -> Mix.raise(sentence)
    end
  end

  defp run(args) do
    cmd = System.get_env("PORTAL_OMP") || "omp"
    name = "omp " <> Enum.join(Enum.take(args, 2), " ")

    with path when is_binary(path) <- System.find_executable(cmd),
         {out, 0} <- System.cmd(path, args),
         {:ok, json} <- JSON.decode(out) do
      {:ok, json}
    else
      nil -> {:error, "omp isn't on the PATH (or set $PORTAL_OMP to it)."}
      {out, code} when is_integer(code) -> {:error, "#{name} failed (#{code}):\n#{excerpt(out)}"}
      {:error, _} -> {:error, "#{name} didn't answer JSON."}
    end
  rescue
    e in ErlangError -> {:error, "Couldn't run omp: #{Exception.message(e)}"}
  end

  defp excerpt(out) do
    out = String.trim(out)
    if String.length(out) > @max_output, do: String.slice(out, 0, @max_output) <> "…", else: out
  end
end
