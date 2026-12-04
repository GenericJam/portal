defmodule Portal.OmpPluginVectorsTest do
  @moduledoc """
  The shared test vectors of the omp plugin (GenericJam/omp-portal), the Mac
  side of Portal in TypeScript. `vectors.json` is what this code makes
  (test/fixtures/omp_plugin/generate.exs): it must still make it, byte for
  byte. `ts_vectors.json` is what the plugin makes: the phone and the Elixir
  host must read it as they read their own.
  """
  # The config vectors set $PORTAL_HOST_CONFIG for a moment.
  use ExUnit.Case, async: false

  alias Mix.Portal.Host
  alias Mix.Portal.Notices
  alias Mix.Portal.Push
  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Wire

  @dir Path.expand("../fixtures/omp_plugin", __DIR__)

  setup_all do
    System.put_env("OMP_PLUGIN_VECTORS_NO_WRITE", "1")
    Code.require_file(Path.join(@dir, "generate.exs"))
    System.delete_env("OMP_PLUGIN_VECTORS_NO_WRITE")

    # The generator, loaded at runtime: called through a variable, so the
    # compiler doesn't look for it.
    %{
      generator: Portal.OmpPluginVectors,
      vectors: @dir |> Path.join("vectors.json") |> File.read!() |> JSON.decode!(),
      ts: @dir |> Path.join("ts_vectors.json") |> File.read!() |> JSON.decode!()
    }
  end

  defp b64(text), do: Base.url_decode64!(text, padding: false)
  defp roundtrip(term), do: term |> JSON.encode!() |> JSON.decode!()

  # A listing's body is JSON whose key order the VM may change between runs:
  # compared as data, with each signature checked.
  defp normalize(listings, public) do
    update_in(listings["cases"], fn cases ->
      for %{"frame" => frame} = c <- cases do
        assert :crypto.verify(:eddsa, :none, frame["body"], b64(frame["sig"]), [public, :ed25519])
        %{c | "frame" => %{frame | "body" => JSON.decode!(frame["body"]), "sig" => :checked}}
      end
    end)
  end

  test "this code still makes vectors.json", %{vectors: vectors, generator: generator} do
    made = roundtrip(generator.deterministic())
    public = b64(vectors["keys"]["public"])

    for {key, value} <- made do
      if key == "listings" do
        assert normalize(value, public) == normalize(vectors[key], public)
      else
        assert {key, vectors[key]} == {key, value}
      end
    end
  end

  test "frames sealed by Wire.encode/3 in vectors.json still open", %{vectors: vectors} do
    for e <- vectors["envelopes"] do
      assert {:ok, e["peer"], e["frame"]} == Wire.decode(b64(e["bytes"]), b64(e["key"]))
    end
  end

  test "the plugin's pairing code reads as the Mac's, with the same check words", %{ts: ts} do
    p = ts["pairing"]
    assert {:ok, pairing} = Directory.from_text(p["code"])
    assert Link.format(pairing.link) == p["link"]
    assert pairing.name == p["name"]
    assert pairing.public_key == b64(p["public"])
    assert pairing.fallbacks == p["fallbacks"]
    assert Directory.check_words(pairing.link, pairing.public_key) == p["check_words"]
  end

  test "the plugin's sealed frames open", %{ts: ts} do
    for e <- ts["envelopes"] do
      assert {:ok, e["peer"], e["frame"]} == Wire.decode(b64(e["bytes"]), b64(e["key"]))
    end
  end

  test "the plugin's signed listing reads as the Elixir host's", %{
    vectors: vectors,
    ts: ts,
    generator: generator
  } do
    public = b64(vectors["keys"]["public"])
    room = vectors["listings"]["mac"]["room"]
    assert {:ok, listing} = Directory.parse_sessions(ts["listing"]["frame"], public, room)
    assert generator.listing_json(listing) == ts["listing"]["parsed"]

    tampered = %{ts["listing"]["frame"] | "body" => ts["listing"]["frame"]["body"] <> " "}
    assert Directory.parse_sessions(tampered, public, room) == :error
  end

  @tag :tmp_dir
  test "the plugin's mac_host.json and push_tokens.json load", %{ts: ts, tmp_dir: tmp} do
    path = Path.join(tmp, "mac_host.json")
    File.write!(path, ts["config"]["text"])
    System.put_env("PORTAL_HOST_CONFIG", path)

    try do
      assert {:ok, config} = Host.load_config()
      expected = ts["config"]["expected"]
      assert Link.format(config.link) == expected["link"]["format"]
      assert config.name == expected["name"]
      assert Base.url_encode64(config.public_key, padding: false) == expected["public"]
      assert config.fallbacks == expected["fallbacks"]
    after
      System.delete_env("PORTAL_HOST_CONFIG")
    end

    tokens_path = Path.join(tmp, "push_tokens.json")
    File.write!(tokens_path, ts["tokens"]["text"])

    loaded =
      Map.new(Push.load_tokens(tokens_path), fn {room, entries} ->
        {room, Enum.map(entries, &Map.update!(&1, :platform, fn p -> Atom.to_string(p) end))}
      end)

    assert roundtrip(loaded) == ts["tokens"]["expected"]
  end

  @tag :tmp_dir
  test "a notify_phone note from the plugin is taken as an agent note", %{ts: ts, tmp_dir: tmp} do
    File.write!(Path.join(tmp, "1796000000000-x.json"), ts["spool"]["text"])
    expected = ts["spool"]["expected"]

    assert [note] = Notices.take(tmp, 0)
    assert roundtrip(note) == expected
    assert File.ls!(tmp) == []
  end
end
