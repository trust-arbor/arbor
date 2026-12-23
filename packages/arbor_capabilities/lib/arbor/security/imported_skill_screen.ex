defmodule Arbor.Security.ImportedSkillScreen do
  @moduledoc """
  The texts in which an imported skill is searched for blocked instructions.

  `Arbor.Security.validate_imported_skill/1` checks every text `views/1` returns
  against the reflexes. An instruction that is refused in plain text is then also
  refused in rot13, base64, url-safe base64 or hex.

  This is heuristic hardening, not a complete defence: it makes an instruction
  harder to hide, and says nothing about whether a skill is harmless. It misses

    * an encoding inside another encoding, because one level is undone
    * an encoded text that is split up, such as base64 wrapped over several lines
      or hex with separators between the bytes
    * an encoded text shorter than 8 characters
    * an encoded text attached to other characters of the same alphabet, if more
      than five of them precede it or any follow it
    * encoded data that is not printable UTF-8 throughout, which is taken for
      binary data
    * every other cipher and escape notation
    * anything the reflexes do not block in plain text

  No text is left out because it is large or because there are many. A limit
  would only tell an attacker how much harmless data to put in front. The work
  grows with the size of the text, so that is what a caller has to limit;
  `Arbor.Common.SkillImporter` refuses a skill above 512 KiB.
  """

  @shortest 8
  @most_skipped 5

  @doc "Returns `text`, its rot13, and every readable text that is encoded in it."
  @spec views(String.t()) :: [String.t(), ...]
  def views(text) when is_binary(text) do
    Enum.uniq(
      [text, rot13(text)] ++
        decode(text, ~r/[A-Za-z0-9+\/]{8,}/, 4, &Base.decode64(&1, padding: false)) ++
        decode(text, ~r/[A-Za-z0-9_-]{8,}/, 4, &Base.url_decode64(&1, padding: false)) ++
        decode(text, ~r/[A-Fa-f0-9]{8,}/, 2, &Base.decode16(&1, case: :mixed))
    )
  end

  # A run of digits can begin before the encoded text does. The importer passes
  # the output of `inspect/2`, where base64 at the start of a line reads
  # `\naHR0`, and after a zero-width space `\u200BaHR0`. These five characters are
  # the longest such prefix.
  defp decode(text, digits, group, decoder) do
    for [run] <- Regex.scan(digits, text),
        skipped <- 0..min(@most_skipped, byte_size(run) - @shortest),
        {:ok, decoded} <- [run |> whole_bytes(skipped, group) |> decoder.()],
        String.printable?(decoded),
        do: decoded
  end

  # A single digit left over at the end does not hold a byte.
  defp whole_bytes(run, skipped, group) do
    size = byte_size(run) - skipped
    binary_part(run, skipped, if(rem(size, group) == 1, do: size - 1, else: size))
  end

  defp rot13(text), do: for(<<byte <- text>>, into: "", do: <<rotate(byte)>>)

  defp rotate(byte) when byte in ?a..?z, do: rem(byte - ?a + 13, 26) + ?a
  defp rotate(byte) when byte in ?A..?Z, do: rem(byte - ?A + 13, 26) + ?A
  defp rotate(byte), do: byte
end
