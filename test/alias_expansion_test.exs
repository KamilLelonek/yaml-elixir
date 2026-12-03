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
end
