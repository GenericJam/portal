defmodule Portal.Collab.Wire do
  @moduledoc """
  The bytes of omp's Collab protocol (`packages/wire/src/index.ts`,
  `@oh-my-pi/pi-wire`, in can1357/oh-my-pi).

  Every binary WebSocket message is an envelope: a 4-byte big-endian peer id,
  then a sealed frame. A guest always sends peer id 0 (the relay rewrites it
  to the sender's id); the host sends 0 to broadcast or a guest's id to target
  it. A sealed frame is a random 12-byte IV followed by the AES-256-GCM
  ciphertext and its 16-byte tag; the plaintext is one JSON frame. The relay
  never sees the key, so it sees only sizes and timing.

  The relay's own control messages (`room-closed`, `peer-joined`, …) are
  plain-text JSON WebSocket messages and carry no session data.
  """

  @proto 3
  @iv_bytes 12
  @tag_bytes 16

  @doc """
  The protocol version this guest speaks (`COLLAB_PROTO`). The host rejects a
  `hello` with another version.
  """
  @spec proto() :: pos_integer()
  def proto, do: @proto

  @doc "Seals `frame` (a JSON-encodable map) and wraps it for the relay."
  @spec encode(map(), binary(), non_neg_integer()) :: binary()
  def encode(frame, key, peer \\ 0) when is_map(frame) do
    <<peer::unsigned-big-32>> <> seal(key, JSON.encode!(frame))
  end

  @doc """
  Opens a binary relay message: `{:ok, peer, frame}` with the frame's
  string-keyed map, or `{:error, :truncated | :bad_key | :bad_json}`. A
  `:bad_key` means the key is wrong or the frame was altered: never retry.
  """
  @spec decode(binary(), binary()) ::
          {:ok, non_neg_integer(), map()} | {:error, :truncated | :bad_key | :bad_json}
  def decode(<<peer::unsigned-big-32, sealed::binary>>, key) do
    with {:ok, json} <- open(key, sealed),
         {:ok, %{} = frame} <- decode_json(json) do
      {:ok, peer, frame}
    end
  end

  def decode(_data, _key), do: {:error, :truncated}

  @doc "AES-256-GCM with a random IV: `<<iv::12 bytes, ciphertext, tag::16 bytes>>`."
  @spec seal(binary(), iodata()) :: binary()
  def seal(<<_::256>> = key, plaintext) do
    iv = :crypto.strong_rand_bytes(@iv_bytes)

    {ct, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, plaintext, <<>>, @tag_bytes, true)

    iv <> ct <> tag
  end

  @doc "The inverse of `seal/2`."
  @spec open(binary(), binary()) :: {:ok, binary()} | {:error, :truncated | :bad_key}
  def open(<<_::256>> = key, sealed) when byte_size(sealed) > @iv_bytes + @tag_bytes do
    <<iv::binary-size(@iv_bytes), rest::binary>> = sealed
    ct_size = byte_size(rest) - @tag_bytes
    <<ct::binary-size(^ct_size), tag::binary-size(@tag_bytes)>> = rest

    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ct, <<>>, tag, false) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      :error -> {:error, :bad_key}
    end
  end

  def open(_key, _sealed), do: {:error, :truncated}

  defp decode_json(json) do
    case JSON.decode(json) do
      {:ok, %{} = frame} -> {:ok, own(frame)}
      _ -> {:error, :bad_json}
    end
  end

  # JSON.decode/1 returns strings that point into the whole decrypted frame.
  # Sent to another process, each becomes its own reference to that frame,
  # and a heap limit that counts binaries (Session, Socket) counts the frame
  # once per string: a transcript of a few MB counted as hundreds. Copies
  # make each string the size it is, and let the frame go.
  defp own(map) when is_map(map), do: Map.new(map, fn {k, v} -> {own(k), own(v)} end)
  defp own(list) when is_list(list), do: Enum.map(list, &own/1)
  defp own(text) when is_binary(text), do: :binary.copy(text)
  defp own(other), do: other

  @doc """
  The guest's first frame. `write_token` proves a link that can prompt; a
  view-only guest sends none and the host treats it as read-only.
  """
  @spec hello(String.t(), binary() | nil) :: map()
  def hello(name, nil), do: %{t: "hello", proto: @proto, name: name}

  def hello(name, token),
    do: %{
      t: "hello",
      proto: @proto,
      name: name,
      writeToken: Base.url_encode64(token, padding: false)
    }

  @doc "Decodes a relay control message (a text WebSocket message)."
  @spec control(binary()) :: {:ok, map()} | :error
  def control(text) do
    case JSON.decode(text) do
      {:ok, %{"t" => _} = msg} -> {:ok, msg}
      _ -> :error
    end
  end
end
