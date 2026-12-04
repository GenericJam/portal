defmodule Portal.Collab.StoreTest do
  # async: false: the secure store is app-wide.
  use ExUnit.Case, async: false

  alias Portal.Collab.Store
  alias Portal.Test.FlakySecureStore

  @rooms for i <- 1..12, do: "store-room-#{i}"

  setup do
    on_exit(fn ->
      FlakySecureStore.restore()
      for r <- ["kept", "other", "m1", "m2", "m3", "m4", "l1" | @rooms], do: Store.delete(r)
    end)
  end

  test "rooms saved at the same moment all stay saved" do
    @rooms
    |> Enum.map(fn room ->
      Task.async(fn -> Store.put(room, %{"link" => "link-" <> room}) end)
    end)
    |> Task.await_many()
    |> Enum.each(&assert(&1 == :ok))

    assert Enum.sort(Enum.map(Store.list(), & &1["room"])) == Enum.sort(@rooms)
  end

  test "a change is refused, not written over the saved rooms, when the store can't be read" do
    :ok = Store.put("kept", %{"link" => "kept-link"})
    FlakySecureStore.install([:get])

    assert {:error, :disk_full} = Store.put("other", %{"link" => "other-link"})
    assert {:error, :disk_full} = Store.delete("anything")

    FlakySecureStore.fail([])
    assert [%{"room" => "kept", "link" => "kept-link"}] = Store.list()
  end

  test "the sessions are listed by machine, by name, then those joined by a link, each by title" do
    studio = %{"machine_room" => "dir-b", "machine" => "Studio"}
    lab = %{"machine_room" => "dir-a", "machine" => "lab"}

    :ok = Store.put("m1", Map.merge(studio, %{"link" => "x", "title" => "Write docs"}))
    :ok = Store.put("m2", Map.merge(lab, %{"link" => "x", "title" => "Fix the parser"}))
    :ok = Store.put("m3", Map.merge(studio, %{"link" => "x", "title" => "fix tests"}))
    :ok = Store.put("m4", Map.merge(studio, %{"link" => "x", "title" => nil}))
    :ok = Store.put("l1", %{"link" => "x", "title" => "Pasted"})

    assert [
             {%{room: "dir-a", name: "lab"}, [%{"room" => "m2"}]},
             {%{room: "dir-b", name: "Studio"},
              [%{"room" => "m3"}, %{"room" => "m1"}, %{"room" => "m4"}]},
             {nil, [%{"room" => "l1", "machine" => nil, "machine_room" => nil, "live" => false}]}
           ] = Portal.Collab.list_by_machine()

    refute Enum.any?(Portal.Collab.list(), &Map.has_key?(&1, "link"))
  end
end
