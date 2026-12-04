defmodule Portal.Collab.Link do
  @moduledoc """
  omp Collab links: the secret that lets Portal join an omp session running
  on another computer (`Portal.Collab`).

  A port of omp's `parseCollabLink` (`packages/collab-web/src/lib/link.ts` in
  can1357/oh-my-pi). Every form omp accepts is accepted here:

    * bare `<roomId>.<key>` (legacy `<roomId>#<key>`) on the default relay,
      `wss://my.omp.sh`;
    * `host[:port]/r/<roomId>.<key>` (wss inferred), `https://…/r/…`,
      `wss://…/r/…`, and `ws://`/`http://` for localhost only;
    * browser links, `https://<web>/#<link>`, whose fragment wins;
    * a `%23` in place of a legacy second `#`.

  The key is the base64url room secret: 32 bytes (the AES-256-GCM room key)
  for a view-only link, or 48 (the key followed by a 16-byte write token) for
  a link that can prompt and interrupt.

  Portal also wraps a link as `portal://collab?l=<link>` (`wrap/1`), so a
  QR made on the Mac (`mix portal.collab`) opens Portal from the phone's
  camera. A system camera can't open `https://my.omp.sh/…` links in Portal:
  that would need App Links / Universal Links files on my.omp.sh.

  A link is a secret: never log it.
  """

  @default_relay "wss://my.omp.sh"
  @key_bytes 32
  @token_bytes 16
  @room_path ~r/^\/r\/([A-Za-z0-9_-]{10,64})(?:\.([A-Za-z0-9_-]+))?$/
  @bare ~r/^([A-Za-z0-9_-]{10,64})[#.]([A-Za-z0-9_-]+)$/
  @local_hosts ["localhost", "127.0.0.1", "::1", "[::1]"]

  @enforce_keys [:ws_url, :room_id, :key]
  defstruct [:ws_url, :room_id, :key, :write_token]

  @type t :: %__MODULE__{
          ws_url: String.t(),
          room_id: String.t(),
          key: <<_::256>>,
          write_token: <<_::128>> | nil
        }

  @doc "The relay omp uses when a link names none."
  @spec default_relay() :: String.t()
  def default_relay, do: @default_relay

  @doc """
  Checks a relay URL (`mix portal.pair --relay` or `--fallback`, a pairing
  code's fallback) and returns its origin in the form links use:
  `wss://host[:port]`, or `ws://` for localhost only. `https://` reads as
  `wss://`. Any host is accepted. A path, query, fragment or user part is
  refused.
  """
  @spec relay_url(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def relay_url(text) when is_binary(text) do
    with {:ok, %URI{path: path, query: nil, fragment: nil, userinfo: nil} = uri}
         when path in [nil, "", "/"] <- URI.new(String.trim(text)),
         {:ok, origin} <- origin(uri) do
      {:ok, origin}
    else
      {:error, "A collab link must be wss:// (plain ws:// only for localhost)."} ->
        {:error, "A relay must be wss:// (plain ws:// only for localhost): #{safe(text)}."}

      _ ->
        {:error, "A relay is wss://host or wss://host:port, not #{safe(text)}."}
    end
  end

  # Shown back to the user, but not a long one.
  defp safe(text), do: text |> String.trim() |> String.slice(0, 80) |> inspect()

  @doc "The origin of the relay a link uses: `wss://host[:port]`, without the room."
  @spec relay(t()) :: String.t()
  def relay(%__MODULE__{ws_url: ws_url, room_id: room}),
    do: String.replace_suffix(ws_url, "/r/" <> room, "")

  @doc "The same room and key on another relay (an origin from `relay_url/1`)."
  @spec on_relay(t(), String.t()) :: t()
  def on_relay(%__MODULE__{room_id: room} = link, origin),
    do: %{link | ws_url: "#{origin}/r/#{room}"}

  @doc "A relay origin's host, for display (`my.omp.sh`)."
  @spec origin_host(String.t()) :: String.t() | nil
  def origin_host(origin) when is_binary(origin), do: URI.parse(origin).host

  @doc """
  Parses any omp Collab link. `{:error, sentence}` explains a refusal in
  words a person can act on.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, String.t()}
  def parse(text) when is_binary(text) do
    text = text |> String.trim() |> String.replace(~r/%23/i, "#")

    text =
      case Regex.run(@bare, text) do
        [_, room, key] -> "#{@default_relay}/r/#{room}.#{key}"
        nil -> if String.contains?(text, "://"), do: text, else: "wss://" <> text
      end

    parse_url(text)
  end

  # The fragment is split off first: a legacy link keeps a raw `#` inside it,
  # which URI.new/1 refuses (browsers' URL keeps it).
  defp parse_url(text) do
    {base, fragment} =
      case String.split(text, "#", parts: 2) do
        [base, fragment] -> {base, fragment}
        [base] -> {base, nil}
      end

    case URI.new(base) do
      {:ok, %URI{} = uri} -> from_uri(%{uri | fragment: fragment})
      {:error, _} -> {:error, "That isn't an omp collab link."}
    end
  end

  defp from_uri(%URI{scheme: scheme, fragment: fragment} = uri)
       when scheme in ["http", "https"] and is_binary(fragment) and fragment != "" do
    case parse(fragment) do
      {:ok, link} -> {:ok, link}
      {:error, _} -> direct(uri)
    end
  end

  defp from_uri(uri), do: direct(uri)

  defp direct(%URI{} = uri) do
    with {:ok, origin} <- origin(uri) do
      case Regex.run(@room_path, uri.path || "") do
        [_, room, key] -> secret(origin, room, key)
        [_, room] -> secret(origin, room, uri.fragment)
        nil -> fragment_link(uri)
      end
    end
  end

  # Non-http(s) deep links may carry a whole collab link in the fragment.
  defp fragment_link(%URI{scheme: scheme, fragment: fragment})
       when scheme not in ["http", "https"] and is_binary(fragment) and fragment != "",
       do: parse(fragment)

  defp fragment_link(_uri), do: {:error, "That collab link has no /r/<room> part."}

  defp origin(%URI{scheme: scheme, host: host, port: port}) when is_binary(host) and host != "" do
    case ws_scheme(scheme) do
      nil ->
        {:error, "A collab link must be wss:// or https://."}

      "ws" when host not in @local_hosts ->
        {:error, "A collab link must be wss:// (plain ws:// only for localhost)."}

      ws ->
        host = if String.contains?(host, ":"), do: "[#{host}]", else: host
        {:ok, "#{ws}://#{host}#{port_suffix(scheme, port)}"}
    end
  end

  defp origin(_uri), do: {:error, "That isn't an omp collab link."}

  defp ws_scheme(s) when s in ["wss", "https"], do: "wss"
  defp ws_scheme(s) when s in ["ws", "http"], do: "ws"
  defp ws_scheme(_), do: nil

  defp port_suffix(scheme, port) when scheme in ["wss", "https"] and port in [nil, 443], do: ""
  defp port_suffix(scheme, port) when scheme in ["ws", "http"] and port in [nil, 80], do: ""
  defp port_suffix(_scheme, port), do: ":#{port}"

  defp secret(_origin, _room, key) when key in [nil, ""],
    do: {:error, "That collab link is missing its key."}

  defp secret(origin, room, key) do
    case Base.url_decode64(key, padding: false) do
      {:ok, <<k::binary-size(@key_bytes)>>} ->
        {:ok, %__MODULE__{ws_url: "#{origin}/r/#{room}", room_id: room, key: k}}

      {:ok, <<k::binary-size(@key_bytes), token::binary-size(@token_bytes)>>} ->
        {:ok,
         %__MODULE__{ws_url: "#{origin}/r/#{room}", room_id: room, key: k, write_token: token}}

      _ ->
        {:error, "That collab link's key is damaged: copy or scan it again."}
    end
  end

  @doc "True for a link that can prompt and interrupt (it carries a write token)."
  @spec writable?(t()) :: boolean()
  def writable?(%__MODULE__{write_token: token}), do: is_binary(token)

  @doc """
  The link in omp's compact form, which `parse/1` reads back: `<room>.<key>`
  on the default relay, `host[:port]/r/<room>.<key>` on another wss relay,
  the full `ws://…` URL on a localhost relay.
  """
  @spec format(t()) :: String.t()
  def format(%__MODULE__{ws_url: ws_url, room_id: room} = link) do
    secret = Base.url_encode64(link.key <> (link.write_token || ""), padding: false)
    origin = String.replace_suffix(ws_url, "/r/" <> room, "")

    cond do
      origin == @default_relay ->
        "#{room}.#{secret}"

      String.starts_with?(origin, "wss://") ->
        "#{String.replace_prefix(origin, "wss://", "")}/r/#{room}.#{secret}"

      true ->
        "#{origin}/r/#{room}.#{secret}"
    end
  end

  @doc "The relay host, for display (`my.omp.sh`)."
  @spec relay_host(t()) :: String.t()
  def relay_host(%__MODULE__{ws_url: ws_url}), do: URI.parse(ws_url).host

  @doc "`portal://collab?l=<link>`: a link that opens Portal."
  @spec wrap(String.t()) :: String.t()
  def wrap(link) when is_binary(link),
    do: "portal://collab?" <> URI.encode_query(%{"l" => link})

  @doc """
  Reads a collab link out of scanned or opened text:

    * `{:ok, link}` from `portal://collab?l=…` or any omp link form;
    * `{:error, sentence}` from an `portal://collab` link that doesn't
      hold a valid one;
    * `:not_collab` for anything else, so other parsers can try it.
  """
  @spec from_text(String.t()) :: {:ok, t()} | {:error, String.t()} | :not_collab
  def from_text(text) when is_binary(text) do
    case Portal.Links.params(text, "collab") do
      {:ok, %{"l" => inner}} -> parse(inner)
      {:ok, _} -> {:error, "That Portal collab code has no link in it."}
      :error -> raw(text)
    end
  end

  defp raw(text) do
    trimmed = String.trim(text)
    if collab_shaped?(trimmed), do: parse(trimmed), else: :not_collab
  end

  # Only text that could be a collab link: a bare <room>.<key>, a /r/ path,
  # or a browser link with a fragment. Other codes (and every other
  # portal:// link) go to the next parser.
  defp collab_shaped?("portal://" <> _), do: false

  defp collab_shaped?(text) do
    Regex.match?(@bare, text) or String.contains?(text, "/r/") or
      (String.starts_with?(text, ["http://", "https://"]) and String.contains?(text, "#"))
  end
end
