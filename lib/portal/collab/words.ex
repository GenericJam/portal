defmodule Portal.Collab.Words do
  @moduledoc """
  The 2048 words that spell a pairing's check words
  (`Portal.Collab.Directory.check_words/2`), 11 bits each.

  The list is the BIP39 English word list, from
  https://github.com/bitcoin/bips/blob/master/bip-0039/english.txt
  (bitcoin/bips, MIT license), kept in `priv/words/bip39_english.txt` and
  built into this module when it compiles. Its words are short, common and
  differ in their first four letters, so they are easy to read out and
  compare.
  """

  # Read at compile time on purpose: priv/ is not shipped to the phone, so
  # Application.app_dir/2 would not find the file at runtime.
  # credo:disable-for-next-line ExSlop.Check.Warning.PathExpandPriv
  @path Path.expand("../../../priv/words/bip39_english.txt", __DIR__)
  @external_resource @path

  @words @path |> File.read!() |> String.split("\n", trim: true) |> List.to_tuple()

  if tuple_size(@words) != 2048, do: raise("#{@path} must hold 2048 words")

  @doc "The word at `index` (0 to 2047)."
  @spec at(0..2047) :: String.t()
  def at(index) when index in 0..2047, do: elem(@words, index)
end
