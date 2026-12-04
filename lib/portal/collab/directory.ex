defmodule Portal.Collab.Directory do
  @moduledoc """
  The Mac directory: a sealed room on an omp Collab relay in which a Mac
  (`mix portal.host`) publishes its shared omp sessions, with their links,
  to the phones paired with it (`mix portal.pair`). A paired phone lists
  them and joins one with a tap, without a QR for each session.

  The room works like a Collab room (`Portal.Collab.Wire`: the same relay,
  envelope and AES-256-GCM sealing), with Portal's own frames:

    * guest → host: `%{"t" => "list", "v" => 1}`, on every (re)connect;
    * guest → host: `%{"t" => "resume", "v" => 1, "sid" => id}`: start the
      saved session `id` (one of the list's `stopped`) on the Mac, so it
      shares itself and joins `sessions`;
    * guest → host: `%{"t" => "new", "v" => 1, "sid" => id, "cwd" => path,
      "text" => first message or ""}`: start a new omp session under the id
      `id` the phone made (a lowercase UUID), in the folder `path` (one of
      the list's `folders`), with `text` as its first message. It is in the
      list's `new` while it starts, then in `sessions` with that `sid`;
    * guest → host: `%{"t" => "push", "v" => 1, "platform" => "android" |
      "ios", "token" => token}`: the phone's push token (FCM or APNs), so
      the Mac can notify it while Portal is closed. A secret too: never
      logged;
    * host → every guest: `%{"t" => "sessions", "v" => 1, "body" => json,
      "sig" => signature}`, after each `list`, `resume` and `new`, and
      whenever the sessions change. `body` is `%{"name" => mac, "room" =>
      room, "at" => ms, "sessions" => [session], "stopped" => [stopped],
      "folders" => [folder], "new" => [new], "push" => [platform],
      "notices" => [notice], "error" => sentence | nil}` as JSON. `error`
      says why the list is empty when the Mac couldn't ask omp.

  `push` names the platforms (`"android"`, `"ios"`) the Mac can send push
  notifications to. A phone on one of them gets a push for each notice, so
  it doesn't post its own.

  A notice is `%{"id", "sid", "kind", "title", "body", "at"}`: something a
  session did that the user should hear about, newest last. `kind` is
  `"done"` (a run finished), `"input"` (the session waits for an answer)
  or `"agent"` (the agent asked to notify, and `body` is its message). `id`
  is unique on that Mac, `sid` is omp's session id, `title` the session's
  title or folder and `at` the time (ms). The Mac keeps a notice for 15
  minutes.

  Every phone holds the room key, so a phone could host the room while the
  Mac is away. The list is therefore signed: the Mac keeps an Ed25519 key,
  the pairing code carries its public half, and the phone takes only lists
  that key signed.

  A session is `%{"id", "sid", "title", "cwd", "model", "busy", "input",
  "participants", "started", "link"}`: omp's `collab list` fields (`sid` is
  omp's session id) and the session's control link
  (`Portal.Collab.Link.format/1`).

  A stopped session is `%{"sid", "title", "cwd", "modified", "open",
  "starting", "error"}`: one of the Mac's newest saved omp sessions that
  isn't shared. `open`: an omp on the Mac has it open without sharing it,
  so it can't be started again; `starting`: the Mac is starting it after a
  `resume`; `error`: why the last start failed. A phone from before
  `stopped` and `sid` ignores both.

  A folder is `%{"path", "used"}`: a folder a recent omp session ran in,
  newest use (`used`, ms) first, where a `new` session may start. A new
  session is `%{"sid", "cwd", "starting", "error"}`: one a `new` asked
  for that omp doesn't share yet, `starting`, or with the `error` that
  stopped it.

  The pairing code is `portal://mac?l=<directory room link>&n=<name>&p=
  <public key>`, then `&f=<relay>` for each fallback relay (at most 3,
  `Portal.Collab.Link.relay_url/1`): the same room and key on another
  relay, which the phone uses while the main one doesn't work. A code
  without `f` has none. Whoever holds the code can open every shared
  session on that Mac with its tools: it is a secret, never logged.
  `check_words/2` are four words both sides show, so a code from somewhere
  else doesn't pass for the Mac's.
  """

  alias Portal.Collab.Link
  alias Portal.Collab.Translate
  alias Portal.Collab.Words

  @v 1
  @max_sessions 100
  @max_name 64
  @max_link 1_024
  @max_body 512_000
  @max_path 1_024
  @max_text 16_384
  @max_token 4_096
  @max_fallbacks 3
  @max_notices 20
  @max_notice_id 64
  @max_notice_body 2_000
  @stopped_keys [:sid, :title, :cwd, :modified, :open, :starting, :error]
  @notice_keys [:id, :sid, :kind, :title, :body, :at]
  @platforms %{"android" => :android, "ios" => :ios}
  @kinds %{"done" => :done, "input" => :input, "agent" => :agent}

  @type session :: %{
          id: String.t(),
          sid: String.t() | nil,
          title: String.t() | nil,
          cwd: String.t() | nil,
          model: String.t() | nil,
          busy: boolean(),
          input: boolean(),
          participants: non_neg_integer(),
          started: integer() | nil,
          link: Link.t()
        }

  @type stopped :: %{
          sid: String.t(),
          title: String.t() | nil,
          cwd: String.t() | nil,
          modified: integer() | nil,
          open: boolean(),
          starting: boolean(),
          error: String.t() | nil
        }

  @type folder :: %{path: String.t(), used: integer() | nil}

  @type new :: %{
          sid: String.t(),
          cwd: String.t() | nil,
          starting: boolean(),
          error: String.t() | nil
        }

  @type new_request :: %{sid: String.t(), cwd: String.t(), text: String.t()}

  @type platform :: :android | :ios

  @type notice :: %{
          id: String.t(),
          sid: String.t() | nil,
          kind: :done | :input | :agent,
          title: String.t(),
          body: String.t(),
          at: integer()
        }

  @type listing :: %{
          name: String.t(),
          sessions: [session()],
          stopped: [stopped()],
          folders: [folder()],
          new: [new()],
          push: [platform()],
          notices: [notice()],
          error: String.t() | nil,
          at: integer()
        }

  @type mac :: %{name: String.t(), room: String.t(), secret: binary()}

  @type pairing :: %{
          link: Link.t(),
          name: String.t(),
          public_key: <<_::256>>,
          fallbacks: [String.t()]
        }

  @doc "The frame a phone sends to ask for the list."
  @spec list_frame() :: map()
  def list_frame, do: %{t: "list", v: @v}

  @doc "True for a guest's `list` frame (decoded, string keys)."
  @spec list?(term()) :: boolean()
  def list?(%{"t" => "list", "v" => @v}), do: true
  def list?(_frame), do: false

  @doc """
  The frame a phone sends with its push token: `platform` is `:android`
  (an FCM token) or `:ios` (an APNs token).
  """
  @spec push_frame(platform(), String.t()) :: map()
  def push_frame(platform, token) when platform in [:android, :ios] and is_binary(token),
    do: %{t: "push", v: @v, platform: Atom.to_string(platform), token: token}

  @doc """
  A guest's `push` frame (decoded, string keys): `{:ok, %{platform,
  token}}` when the platform is `"android"` or `"ios"` and the token is
  printable ASCII, 1 to #{@max_token} bytes. `:error` for anything else.
  """
  @spec push_request(term()) :: {:ok, %{platform: platform(), token: String.t()}} | :error
  def push_request(%{"t" => "push", "v" => @v, "platform" => platform, "token" => token})
      when is_map_key(@platforms, platform) and is_binary(token) and
             byte_size(token) in 1..@max_token//1 do
    if Regex.match?(~r/\A[\x21-\x7e]+\z/, token),
      do: {:ok, %{platform: Map.fetch!(@platforms, platform), token: token}},
      else: :error
  end

  def push_request(_frame), do: :error

  @doc "The frame a phone sends to start the stopped session `sid` on the Mac."
  @spec resume_frame(String.t()) :: map()
  def resume_frame(sid), do: %{t: "resume", v: @v, sid: sid}

  @doc "A guest's `resume` frame (decoded, string keys): `{:ok, sid}`, else `:error`."
  @spec resume_sid(term()) :: {:ok, String.t()} | :error
  def resume_sid(%{"t" => "resume", "v" => @v, "sid" => sid}) do
    if sid?(sid), do: {:ok, sid}, else: :error
  end

  def resume_sid(_frame), do: :error

  @doc """
  The frame a phone sends to start a new session on the Mac: under the id
  `sid` (a lowercase UUID the phone made), in the folder `cwd` (one of the
  listing's `folders`), with `text` as its first message (`""` for none).
  """
  @spec new_frame(String.t(), String.t(), String.t()) :: map()
  def new_frame(sid, cwd, text), do: %{t: "new", v: @v, sid: sid, cwd: cwd, text: text}

  @doc """
  A guest's `new` frame (decoded, string keys): `{:ok, %{sid, cwd, text}}`
  when `sid` is a session id (`sid?/1`), `cwd` an absolute path and `text`
  at most #{div(@max_text, 1024)} KiB, neither with a NUL. `:error` for
  anything else. The host still checks that it offered `cwd`.
  """
  @spec new_request(term()) :: {:ok, new_request()} | :error
  def new_request(%{"t" => "new", "v" => @v, "sid" => sid, "cwd" => cwd, "text" => text}) do
    if sid?(sid) and path?(cwd) and is_binary(text) and byte_size(text) <= @max_text and
         String.valid?(text) and not String.contains?(text, <<0>>),
       do: {:ok, %{sid: sid, cwd: cwd, text: text}},
       else: :error
  end

  def new_request(_frame), do: :error

  # An absolute path, bounded, without control characters: the phone sends
  # it back as is, and the Mac starts a session in it.
  defp path?(path) do
    is_binary(path) and byte_size(path) <= @max_path and String.starts_with?(path, "/") and
      String.valid?(path) and not Regex.match?(~r/[\p{Cc}]/u, path)
  end

  @doc """
  True for a string shaped like an omp session id: lowercase hex and dashes
  (a UUID), never with a leading dash, so an id can't read as an option on a
  command line.
  """
  @spec sid?(term()) :: boolean()
  def sid?(sid), do: is_binary(sid) and Regex.match?(~r/\A[0-9a-f][0-9a-f-]{7,63}\z/, sid)

  @doc "A new signing key for a Mac: `{public, secret}`."
  @spec new_keys() :: {<<_::256>>, binary()}
  def new_keys, do: :crypto.generate_key(:eddsa, :ed25519)

  @doc """
  The frame the Mac sends: each shared session as `{host, link}` (`host` an
  entry of `omp collab list --json`, `link` its control link), signed with
  the Mac's `secret` key. `extra` adds its `stopped` sessions
  (`stopped()` maps), its `folders` (`folder()` maps), its `new`
  sessions (`new()` maps), the platforms it can `push` to and its
  `notices` (`notice()` maps), each `[]` when left out. The signed body also
  names the Mac's room and the time `at` (ms), so a list can't be replayed
  into another room, or after a newer one.
  """
  @spec sessions_frame(mac(), [{map(), Link.t()}], String.t() | nil, integer(), keyword()) ::
          map()
  def sessions_frame(%{name: name, room: room, secret: secret}, sessions, error, at, extra \\ []) do
    body =
      JSON.encode!(%{
        name: name,
        room: room,
        at: at,
        sessions: Enum.map(sessions, fn {host, link} -> session_json(host, link) end),
        stopped: Enum.map(Keyword.get(extra, :stopped, []), &Map.take(&1, @stopped_keys)),
        folders: Enum.map(Keyword.get(extra, :folders, []), &Map.take(&1, [:path, :used])),
        new:
          Enum.map(Keyword.get(extra, :new, []), &Map.take(&1, [:sid, :cwd, :starting, :error])),
        push: Keyword.get(extra, :push, []),
        notices: Enum.map(Keyword.get(extra, :notices, []), &Map.take(&1, @notice_keys)),
        error: error
      })

    sig = :crypto.sign(:eddsa, :none, body, [secret, :ed25519])
    %{t: "sessions", v: @v, body: body, sig: Base.url_encode64(sig, padding: false)}
  end

  defp session_json(host, link) do
    %{
      id: host["instanceId"],
      sid: host["sessionId"],
      title: host["sessionName"],
      cwd: host["cwd"],
      model: model(host["model"]),
      busy: host["busy"] == true,
      input: host["inputRequired"] == true,
      participants: host["participants"],
      started: host["startedAt"],
      link: Link.format(link)
    }
  end

  defp model(%{"provider" => p, "id" => id}) when is_binary(p) and is_binary(id), do: "#{p}/#{id}"
  defp model(_other), do: nil

  @doc """
  A Mac's `sessions` frame (decoded, string keys), taken only when the Mac's
  `public_key` signed it for the directory room `room`, then checked field
  by field: strings bounded, at most #{@max_sessions} each of sessions,
  stopped ones, folders and new ones, each link parsed. A session without a
  valid id or link, a stopped or new one without a valid `sid`, or a folder
  without an absolute path, is left out. So is a notice without an id, a
  known kind or a time, and the list keeps the #{@max_notices} newest.
  Unknown push platforms are left out. `:error` for any other frame. The
  caller drops a listing older (`at`) than the last one.
  """
  @spec parse_sessions(term(), <<_::256>>, String.t()) :: {:ok, listing()} | :error
  def parse_sessions(
        %{"t" => "sessions", "v" => @v, "body" => body, "sig" => sig},
        public_key,
        room
      )
      when is_binary(body) and byte_size(body) <= @max_body and is_binary(sig) do
    with {:ok, sig} <- Base.url_decode64(sig, padding: false),
         true <- :crypto.verify(:eddsa, :none, body, sig, [public_key, :ed25519]),
         {:ok, %{"sessions" => sessions, "room" => ^room, "at" => at} = listing}
         when is_list(sessions) and is_integer(at) <- JSON.decode(body) do
      {:ok,
       %{
         name: name(listing["name"]),
         sessions: sessions |> Enum.take(@max_sessions) |> Enum.flat_map(&session/1),
         stopped:
           listing["stopped"] |> list() |> Enum.take(@max_sessions) |> Enum.flat_map(&stopped/1),
         folders:
           listing["folders"] |> list() |> Enum.take(@max_sessions) |> Enum.flat_map(&folder/1),
         new: listing["new"] |> list() |> Enum.take(@max_sessions) |> Enum.flat_map(&new/1),
         push: listing["push"] |> list() |> Enum.flat_map(&platform/1) |> Enum.uniq(),
         notices:
           listing["notices"] |> list() |> Enum.take(-@max_notices) |> Enum.flat_map(&notice/1),
         error: if(is_binary(listing["error"]), do: Translate.reason(listing["error"])),
         at: at
       }}
    else
      _ -> :error
    end
  end

  def parse_sessions(_frame, _public_key, _room), do: :error

  defp session(%{"id" => id, "link" => text} = s)
       when is_binary(id) and is_binary(text) and byte_size(text) <= @max_link do
    with true <- id != "" and byte_size(id) <= 64,
         {:ok, link} <- Link.parse(text) do
      [
        %{
          id: id,
          sid: if(sid?(s["sid"]), do: s["sid"]),
          title: Translate.label(s["title"]),
          cwd: Translate.label(s["cwd"]),
          model: Translate.label(s["model"]),
          busy: s["busy"] == true,
          input: s["input"] == true,
          participants: count(s["participants"]),
          started: if(is_integer(s["started"]), do: s["started"]),
          link: link
        }
      ]
    else
      _ -> []
    end
  end

  defp session(_other), do: []

  defp stopped(%{"sid" => sid} = s) do
    if sid?(sid) do
      [
        %{
          sid: sid,
          title: Translate.label(s["title"]),
          cwd: Translate.label(s["cwd"]),
          modified: if(is_integer(s["modified"]), do: s["modified"]),
          open: s["open"] == true,
          starting: s["starting"] == true,
          error: if(is_binary(s["error"]), do: Translate.reason(s["error"]))
        }
      ]
    else
      []
    end
  end

  defp stopped(_other), do: []

  defp folder(%{"path" => path} = f) do
    if path?(path),
      do: [%{path: path, used: if(is_integer(f["used"]), do: f["used"])}],
      else: []
  end

  defp folder(_other), do: []

  defp new(%{"sid" => sid} = n) do
    if sid?(sid) do
      [
        %{
          sid: sid,
          cwd: Translate.label(n["cwd"]),
          starting: n["starting"] == true,
          error: if(is_binary(n["error"]), do: Translate.reason(n["error"]))
        }
      ]
    else
      []
    end
  end

  defp new(_other), do: []

  defp platform(name) when is_map_key(@platforms, name), do: [Map.fetch!(@platforms, name)]
  defp platform(_other), do: []

  defp notice(%{"id" => id, "kind" => kind, "at" => at} = n)
       when is_binary(id) and byte_size(id) in 1..@max_notice_id//1 and
              is_map_key(@kinds, kind) and is_integer(at) do
    [
      %{
        id: id,
        sid: if(sid?(n["sid"]), do: n["sid"]),
        kind: Map.fetch!(@kinds, kind),
        title: Translate.label(n["title"]) || "omp",
        body: notice_body(n["body"]),
        at: at
      }
    ]
  end

  defp notice(_other), do: []

  # Shown in a notification: no control or direction characters but line
  # breaks, and at most #{@max_notice_body} characters.
  defp notice_body(text) when is_binary(text) do
    text = text |> String.replace(~r/[^\n\P{Cc}]|\p{Cf}/u, "") |> String.trim()

    if String.length(text) > @max_notice_body,
      do: String.slice(text, 0, @max_notice_body - 1) <> "…",
      else: text
  end

  defp notice_body(_text), do: ""

  defp list(items) when is_list(items), do: items
  defp list(_other), do: []

  defp count(n) when is_integer(n) and n >= 0, do: min(n, 999)
  defp count(_n), do: 0

  # The name is shown as is: no control or direction characters (which could
  # make it read as something else), and short.
  defp name(text) when is_binary(text) do
    text = String.replace(text, ~r/[\p{Cc}\p{Cf}]/u, "") |> String.trim()

    cond do
      text == "" -> "Mac"
      String.length(text) > @max_name -> String.slice(text, 0, @max_name - 1) <> "…"
      true -> text
    end
  end

  defp name(_text), do: "Mac"

  @doc "A new directory room on `relay`: a random room id and key."
  @spec new_room(String.t()) :: Link.t()
  def new_room(relay \\ Link.default_relay()) do
    room = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    %Link{ws_url: "#{relay}/r/#{room}", room_id: room, key: :crypto.strong_rand_bytes(32)}
  end

  @doc """
  The pairing code for the directory room `link` of the Mac `name`, whose
  lists `public_key` signs, with the `fallbacks` relays (origins from
  `fallbacks/2`).
  """
  @spec pair_link(Link.t(), String.t(), <<_::256>>, [String.t()]) :: String.t()
  def pair_link(%Link{write_token: nil} = link, name, <<_::256>> = public_key, fallbacks \\ [])
      when length(fallbacks) <= @max_fallbacks do
    "portal://mac?" <>
      URI.encode_query(
        [
          {"l", Link.format(link)},
          {"n", name},
          {"p", Base.url_encode64(public_key, padding: false)}
        ] ++ Enum.map(fallbacks, &{"f", &1})
      )
  end

  @doc """
  The fallback relays of a room on `main` (an origin): each checked with
  `Portal.Collab.Link.relay_url/1`, once each, without `main`, at most
  #{@max_fallbacks}. `{:error, sentence}` for a bad one or too many.
  """
  @spec fallbacks([String.t()], String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def fallbacks(urls, main) when is_list(urls) do
    checked =
      Enum.reduce_while(urls, {:ok, []}, fn url, {:ok, acc} ->
        case is_binary(url) && Link.relay_url(url) do
          {:ok, origin} -> {:cont, {:ok, [origin | acc]}}
          {:error, sentence} -> {:halt, {:error, sentence}}
          false -> {:halt, {:error, "A relay is a wss:// URL."}}
        end
      end)

    with {:ok, origins} <- checked do
      origins = origins |> Enum.reverse() |> Enum.uniq() |> Enum.reject(&(&1 == main))

      if length(origins) <= @max_fallbacks,
        do: {:ok, origins},
        else: {:error, "At most #{@max_fallbacks} fallback relays."}
    end
  end

  @doc """
  The check words of a pairing: four words (44 bits) that `mix portal.pair`
  shows, and so does the phone before it pairs. The same words mean the
  same room, key and Mac.
  """
  @spec check_words(Link.t(), <<_::256>>) :: [String.t()]
  def check_words(%Link{room_id: room, key: key}, <<_::256>> = public_key) do
    <<a::11, b::11, c::11, d::11, _::bitstring>> =
      :crypto.hash(:sha256, [room, 0, key, public_key])

    Enum.map([a, b, c, d], &Words.at/1)
  end

  @doc """
  Reads a pairing code out of scanned or opened text: `{:ok, pairing}`,
  `{:error, sentence}` for an `portal://mac` code that doesn't hold a
  valid one, `:not_mac` for anything else.
  """
  @spec from_text(String.t()) :: {:ok, pairing()} | {:error, String.t()} | :not_mac
  def from_text(text) when is_binary(text) do
    text = String.trim(text)

    case Portal.Links.params(text, "mac") do
      {:ok, %{"l" => inner, "p" => p} = params} ->
        with {:ok, %Link{write_token: nil} = link} <- Link.parse(inner),
             {:ok, <<_::256>> = public_key} <- Base.url_decode64(p, padding: false),
             {:ok, fallbacks} <- fallbacks(repeated(text, "f"), Link.relay(link)) do
          {:ok,
           %{link: link, name: name(params["n"]), public_key: public_key, fallbacks: fallbacks}}
        else
          _ -> {:error, "That Mac pairing code is damaged: show it again."}
        end

      {:ok, _} ->
        {:error, "That Mac pairing code is incomplete: run mix portal.pair again."}

      :error ->
        :not_mac
    end
  end

  # Every value of a query parameter that may repeat, in order.
  defp repeated(text, name) do
    for {^name, value} <- URI.query_decoder(URI.parse(text).query || ""), do: value
  end
end
