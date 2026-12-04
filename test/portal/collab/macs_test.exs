defmodule Portal.Collab.MacsTest do
  # async: false: the secure store is app-wide.
  use ExUnit.Case, async: false

  alias Portal.Collab.Directory
  alias Portal.Collab.Link
  alias Portal.Collab.Macs
  alias Portal.Test.FlakySecureStore

  setup do
    first = Directory.new_room("wss://relay.example")
    second = Directory.new_room("wss://relay.example")
    {key, _secret} = Directory.new_keys()

    on_exit(fn ->
      FlakySecureStore.restore()
      for l <- [first, second], do: Macs.delete(l.room_id)
    end)

    %{first: first, second: second, key: key}
  end

  test "a paired Mac is kept with its link and key until forgotten; pairing again replaces it",
       %{first: first, second: second, key: key} do
    :ok = Macs.put(%{link: first, name: "Studio", public_key: key})
    :ok = Macs.put(%{link: second, name: "Laptop", public_key: key})

    assert [%{"name" => "Laptop"}, %{"name" => "Studio"}] = Macs.list()

    assert %{"room" => room, "name" => "Studio", "link" => text, "paired" => paired} =
             Macs.get(first.room_id)

    assert room == first.room_id
    assert text == Link.format(first)
    assert is_integer(paired)

    assert %{link: %Link{room_id: ^room, key: room_key}, name: "Studio", public_key: ^key} =
             Macs.pairing(room)

    assert room_key == first.key

    :ok = Macs.put(%{link: first, name: "Studio (renamed)", public_key: key})
    assert [%{"name" => "Studio (renamed)"}, %{"name" => "Laptop"}] = Macs.list()

    :ok = Macs.delete(first.room_id)
    assert Macs.get(first.room_id) == nil
    assert Macs.pairing(first.room_id) == nil
    assert [%{"name" => "Laptop"}] = Macs.list()
  end

  test "a change is refused, not written over the paired Macs, when the store can't be read", %{
    first: first,
    second: second,
    key: key
  } do
    :ok = Macs.put(%{link: first, name: "Studio", public_key: key})
    FlakySecureStore.install([:get])

    assert {:error, :disk_full} = Macs.put(%{link: second, name: "Laptop", public_key: key})
    assert {:error, :disk_full} = Macs.delete(first.room_id)
    assert Macs.list() == []

    FlakySecureStore.fail([])
    assert [%{"name" => "Studio"}] = Macs.list()
  end
end
