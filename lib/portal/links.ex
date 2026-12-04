defmodule Portal.Links do
  @moduledoc """
  What a scanned QR, a pasted link or a link another app opens Portal with
  holds:

    * `portal://mac?l=…&n=…&p=…`: a machine's pairing code, from
      `mix portal.pair` (`Portal.Collab.Directory`);
    * `portal://collab?l=…`: an omp Collab link, from `mix portal.collab`
      (`Portal.Collab.Link`); omp's own links (`https://my.omp.sh/#…`, a
      bare `<room>.<key>`) are read too.

  The `portal` scheme is declared by `url_schemes` in `mob.exs`; a link the
  app is opened with arrives at the screen showing as `{:link, %{url: link}}`.
  Any app can open one, so every result is only a question for the user:
  nothing pairs or joins until they confirm.
  """

  alias Portal.Collab.Directory
  alias Portal.Collab.Link

  @type result ::
          {:mac, Directory.pairing()}
          | {:collab, Link.t()}
          | {:error, String.t()}

  @doc "Reads `text`: a pairing code, a Collab link, or `{:error, sentence}`."
  @spec handle(String.t()) :: result()
  def handle(text) when is_binary(text) do
    with :not_mac <- Directory.from_text(text),
         :not_collab <- Link.from_text(text) do
      {:error, "That isn't a Portal pairing code or an omp collab link."}
    else
      {:ok, %Link{} = link} -> {:collab, link}
      {:ok, pairing} -> {:mac, pairing}
      {:error, sentence} -> {:error, sentence}
    end
  end

  @doc """
  The query parameters of a `portal://<host>?…` link, or `:error` when
  `text` isn't one.
  """
  @spec params(String.t(), String.t()) :: {:ok, %{String.t() => String.t()}} | :error
  def params(text, host) when is_binary(text) do
    case URI.parse(text) do
      %URI{scheme: "portal", host: ^host, query: query} when is_binary(query) ->
        {:ok, URI.decode_query(query)}

      _ ->
        :error
    end
  end
end
