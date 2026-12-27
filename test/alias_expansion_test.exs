defmodule YamlElixir.AliasExpansionTest do
  # Regression tests for GHSA-598v-rvxm-fcp8 (CVE-2026-140436): nested
  # aliases ("billion laughs") must not expand into an exponentially large
  # result.
  use ExUnit.Case, async: true

  # Every probe runs in its own process with this heap cap, so a regression
  # kills only that process and not the whole test VM.
  @heap_cap_words div(256 * 1024 * 1024, :erlang.system_info(:wordsize))

  # `levels` nested anchors, each holding 9 aliases to the previous one.
  # 12 levels is about 1 KiB of YAML that expands to more than 9^13 nodes.
  defp alias_bomb(levels) do
    base = "l0: &l0\n" <> String.duplicate("  - lol\n", 9)

    rest =
      for i <- 1..levels//1, into: "" do
        "l#{i}: &l#{i}\n" <> String.duplicate("  - *l#{i - 1}\n", 9)
      end

    base <> rest
  end

  defp capped(fun) do
    task =
      Task.async(fn ->
        Process.flag(:max_heap_size, %{size: @heap_cap_words, kill: true, error_logger: false})
        fun.()
      end)

    Task.await(task, 30_000)
  end

  defp assert_max_nodes_error(result) do
    assert {:error, %YamlElixir.ParsingError{type: :max_nodes_exceeded} = error} = result
    assert Exception.message(error) =~ "max_nodes"
  end

  test "rejects an alias bomb with a parsing error instead of exhausting memory" do
    yaml = alias_bomb(12)
    assert byte_size(yaml) < 1_100

    assert_max_nodes_error(capped(fn -> YamlElixir.read_from_string(yaml) end))
  end

  test "rejects an alias bomb when merge_anchors is enabled" do
    yaml = alias_bomb(12)

    assert_max_nodes_error(
      capped(fn -> YamlElixir.read_from_string(yaml, merge_anchors: true) end)
    )
  end

  test "rejects an alias bomb when maps_as_keywords is enabled" do
    yaml = alias_bomb(12)

    assert_max_nodes_error(
      capped(fn -> YamlElixir.read_from_string(yaml, maps_as_keywords: true) end)
    )
  end

  test "rejects an alias bomb in read_all_from_string" do
    yaml = alias_bomb(12)
    assert_max_nodes_error(capped(fn -> YamlElixir.read_all_from_string(yaml) end))
  end

  test "rejects an alias bomb in a file" do
    path =
      Path.join(
        System.tmp_dir!(),
        "yaml_elixir_alias_bomb_#{System.unique_integer([:positive])}.yml"
      )

    File.write!(path, alias_bomb(12))
    on_exit(fn -> File.rm(path) end)

    assert_max_nodes_error(capped(fn -> YamlElixir.read_from_file(path) end))
  end

  test "bang functions raise YamlElixir.ParsingError for an alias bomb" do
    yaml = alias_bomb(12)

    result =
      capped(fn ->
        try do
          YamlElixir.read_from_string!(yaml)
        rescue
          error in YamlElixir.ParsingError -> {:raised, error}
        end
      end)

    assert {:raised, %YamlElixir.ParsingError{type: :max_nodes_exceeded}} = result
  end

  # The same anchors, inside a mapping that is the key of another mapping.
  # Six levels are past the default limit, yet finish quickly without it.
  defp alias_bomb_in_key(levels) do
    key = levels |> alias_bomb() |> String.replace(~r/^/m, "  ") |> String.trim()
    "? #{key}\n: v\n" <> for(i <- 1..40, into: "", do: "k#{i}: #{i}\n")
  end

  test "rejects an alias bomb in a mapping used as a key" do
    yaml = alias_bomb_in_key(6)

    for options <- [[], [merge_anchors: true], [maps_as_keywords: true]],
        read <- [&YamlElixir.read_from_string/2, &YamlElixir.read_all_from_string/2] do
      # Without the limit the result is huge once copied, so it stays in the
      # parsing process.
      assert_max_nodes_error(
        capped(fn ->
          with {:ok, _} <- read.(yaml, options), do: :parsed
        end)
      )
    end
  end

  test "counts the nodes of a mapping used as a key" do
    yaml = "? {a: 1, b: 2}\n: v\n"

    assert {:ok, _} = YamlElixir.read_from_string(yaml, max_nodes: 6)
    assert_max_nodes_error(YamlElixir.read_from_string(yaml, max_nodes: 4))
  end

  test "documents with a moderate amount of aliases still parse" do
    # 4 levels expand to about 66 thousand nodes, well under the default limit.
    yaml = alias_bomb(4)

    assert {:ok, %{"l4" => l4}} = capped(fn -> YamlElixir.read_from_string(yaml) end)
    assert length(l4) == 9
    assert l4 |> List.flatten() |> length() == 9 * 9 * 9 * 9 * 9
  end

  test "the max_nodes option lowers the limit" do
    yaml = alias_bomb(2)

    assert {:ok, _} = YamlElixir.read_from_string(yaml)
    assert_max_nodes_error(YamlElixir.read_from_string(yaml, max_nodes: 50))
  end

  test "the max_nodes limit is shared by all documents of a stream" do
    yaml = "- a\n- b\n---\n- c\n- d\n"

    assert {:ok, [["a", "b"], ["c", "d"]]} = YamlElixir.read_all_from_string(yaml, max_nodes: 8)
    assert_max_nodes_error(YamlElixir.read_all_from_string(yaml, max_nodes: 7))
  end

  test "max_nodes: :infinity turns the limit off" do
    yaml = alias_bomb(2)
    assert {:ok, %{"l2" => _}} = YamlElixir.read_from_string(yaml, max_nodes: :infinity)
  end

  test "an invalid max_nodes value raises ArgumentError" do
    assert_raise ArgumentError, ~r/max_nodes/, fn ->
      YamlElixir.read_from_string("a: 1", max_nodes: 0)
    end

    assert_raise ArgumentError, ~r/max_nodes/, fn ->
      YamlElixir.read_from_string("a: 1", max_nodes: "10")
    end
  end

  # An anchored scalar, then `levels` anchored lists of 9 aliases each.
  defp scalar_bomb(scalar, levels) do
    "l0: &l0 #{scalar}\n" <>
      for level <- 1..levels, into: "" do
        "l#{level}: &l#{level}\n" <> String.duplicate("  - *l#{level - 1}\n", 9)
      end
  end

  defp assert_max_scalar_bytes_error(result) do
    assert {:error, %YamlElixir.ParsingError{type: :max_scalar_bytes_exceeded} = error} = result
    assert Exception.message(error) =~ ":max_scalar_bytes"
  end

  test "rejects aliases of a long integer by default" do
    yaml = scalar_bomb("0x" <> String.duplicate("f", 40_000), 4)

    assert_max_scalar_bytes_error(YamlElixir.read_from_string(yaml))
    assert_max_scalar_bytes_error(YamlElixir.read_all_from_string(yaml))
  end

  test "counts the bytes of aliased strings and integers" do
    for scalar <- [String.duplicate("a", 1000), "0x" <> String.duplicate("f", 2000)] do
      yaml = scalar_bomb(scalar, 1)

      assert {:ok, _} = YamlElixir.read_from_string(yaml, max_scalar_bytes: 11_000)
      assert_max_scalar_bytes_error(YamlElixir.read_from_string(yaml, max_scalar_bytes: 9_000))
    end
  end

  test "counts the bytes of keys" do
    key = String.duplicate("k", 1000)

    for yaml <- ["#{key}: 1\n", "? [#{key}]\n: 1\n", "? {#{key}: 1}\n: 1\n"] do
      assert {:ok, _} = YamlElixir.read_from_string(yaml, max_scalar_bytes: 1_100)
      assert_max_scalar_bytes_error(YamlElixir.read_from_string(yaml, max_scalar_bytes: 900))
    end
  end

  test "counts the bytes of strings and keys that start with a colon" do
    name = ":" <> String.duplicate("a", 200)

    for yaml <- ["a: #{name}\n", "#{name}: 1\n"] do
      assert_max_scalar_bytes_error(YamlElixir.read_from_string(yaml, max_scalar_bytes: 100))
    end
  end

  test "max_scalar_bytes: :infinity turns only the size limit off" do
    yaml = scalar_bomb("0x" <> String.duplicate("f", 40_000), 4)

    assert {:ok, _} = YamlElixir.read_from_string(yaml, max_scalar_bytes: :infinity)

    assert_max_nodes_error(
      YamlElixir.read_from_string(alias_bomb(6), max_scalar_bytes: :infinity)
    )
  end

  test "scalars without aliases stay under twice the input size" do
    # The default limit relies on this. These are the forms that grow most:
    # an escape for a 3-byte character, UTF-16 input and short integers.
    utf16 = :unicode.characters_to_binary("- " <> String.duplicate("語", 500), :utf8, :utf16)

    for yaml <- [
          ~s(["#{String.duplicate("\\L", 500)}"]),
          <<0xFE, 0xFF>> <> utf16,
          "[" <> Enum.map_join(1..500, ",", fn _ -> "1" end) <> "]",
          "[" <> Enum.map_join(1..500, ",", fn _ -> "256" end) <> "]"
        ] do
      assert {:ok, [_ | _]} =
               YamlElixir.read_from_string(yaml, max_scalar_bytes: 2 * byte_size(yaml))
    end
  end

  test "raises on an invalid max_scalar_bytes" do
    for invalid <- [0, -1, 1.5, nil, "100"] do
      assert_raise ArgumentError, ~r/:max_scalar_bytes/, fn ->
        YamlElixir.read_from_string("a: 1", max_scalar_bytes: invalid)
      end
    end
  end
end
