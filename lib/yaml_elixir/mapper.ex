defmodule YamlElixir.Mapper do
  # yamerl resolves every `*alias` to the same shared term, so its output stays
  # as small as the input. Converting that output walks it as a tree and
  # copies an anchored node once per alias, so nested anchors grow the result
  # exponentially ("billion laughs", GHSA-598v-rvxm-fcp8). Every node built
  # here is counted, and the conversion stops with a ParsingError once the
  # count passes the `:max_nodes` limit.
  @default_max_nodes 1_000_000
  @budget_key :__yaml_elixir_node_budget__

  # A long scalar counts as one node per alias but is copied or hashed in full.
  @default_max_scalar_bytes 64_000_000
  @scalar_budget_key :__yaml_elixir_scalar_budget__

  @doc false
  def default_max_nodes, do: @default_max_nodes

  @doc false
  def default_max_scalar_bytes, do: @default_max_scalar_bytes

  def process(yaml, options) do
    options =
      options
      |> put_budget(@budget_key, :max_nodes, @default_max_nodes)
      |> put_budget(@scalar_budget_key, :max_scalar_bytes, @default_max_scalar_bytes)

    do_process(yaml, options)
  end

  defp do_process(nil, options), do: empty_container(options)
  defp do_process(yaml, options) when is_list(yaml), do: Enum.map(yaml, &do_process(&1, options))

  defp do_process(yaml, options) do
    yaml
    |> _to_map(options)
    |> extract_map(options)
  end

  defp put_budget(options, budget_key, option, default) do
    case Keyword.get(options, option, default) do
      :infinity -> Keyword.put(options, budget_key, nil)
      limit -> Keyword.put(options, budget_key, {:counters.new(1, []), limit})
    end
  end

  defp count_node(options) do
    case Keyword.fetch!(options, @budget_key) do
      nil ->
        :ok

      {counter, limit} ->
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) > limit do
          raise YamlElixir.ParsingError,
            type: :max_nodes_exceeded,
            message:
              "YAML document expands to more than #{limit} nodes, " <>
                "probably through aliases of nested anchors; " <>
                "if you trust the input, raise the limit with the :max_nodes option"
        end

        :ok
    end
  end

  defp count_scalar(scalar, options) do
    case Keyword.fetch!(options, @scalar_budget_key) do
      nil ->
        :ok

      {counter, limit} ->
        :counters.add(counter, 1, scalar_bytes(scalar))

        if :counters.get(counter, 1) > limit do
          raise YamlElixir.ParsingError,
            type: :max_scalar_bytes_exceeded,
            message:
              "strings and integers of the YAML document expand to more than #{limit} bytes, " <>
                "probably through aliases of a long value; " <>
                "if you trust the input, raise the limit with the :max_scalar_bytes option"
        end

        :ok
    end
  end

  defp scalar_bytes(scalar) when is_binary(scalar), do: byte_size(scalar)
  defp scalar_bytes(scalar) when is_integer(scalar), do: :erlang.external_size(scalar)
  defp scalar_bytes(_scalar), do: 0

  defp _to_map(node, options) do
    count_node(options)
    node_to_map(node, options)
  end

  defp node_to_map({:yamerl_doc, document}, options), do: _to_map(document, options)

  defp node_to_map({:yamerl_seq, :yamerl_node_seq, _tag, _loc, seq, _n}, options),
    do: Enum.map(seq, &_to_map(&1, options))

  defp node_to_map({:yamerl_map, :yamerl_node_map, _tag, _loc, map_tuples}, options) do
    if Keyword.get(options, :merge_anchors) == true and
         Keyword.get(options, :maps_as_keywords) != true do
      tuples_to_merged_map(map_tuples, %{}, %{}, options)
    else
      _tuples_to_map(map_tuples, empty_container(options), options)
    end
  end

  defp node_to_map({:yaml_elixir_keyword_list, _module, _tag, _loc, tuples}, options) do
    tuples
    |> _tuples_to_map(empty_container(options), options)
    |> to_keyword_list()
  end

  defp node_to_map(
         {:yamerl_str, :yamerl_node_str, _tag, _loc, <<?:, _::binary>> = element},
         options
       ) do
    count_scalar(element, options)
    key_for(element, options)
  end

  defp node_to_map({:yamerl_null, :yamerl_node_null, _tag, _loc}, _options), do: nil
  defp node_to_map({:yamerl_null, :yamerl_node_null_json, _tag, _loc}, _options), do: nil

  defp node_to_map({_yamler_element, _yamler_node_element, _tag, _loc, elem}, options) do
    count_scalar(elem, options)
    elem
  end

  defp to_keyword_list(map) when is_map(map) do
    for {key, value} <- map,
        do: {key, value}
  end

  defp to_keyword_list(keyword_list), do: keyword_list

  defp _tuples_to_map(tuples, map, options) do
    aggregator = maps_aggregator(options)

    Enum.reduce(tuples, map, fn {key, val}, acc ->
      aggregator.(acc, tuple_key(key, options), _to_map(val, options))
    end)
  end

  defp key_for(<<?:, name::binary>> = original_name, options) do
    options
    |> Keyword.get(:atoms)
    |> maybe_atom(name, original_name)
  end

  defp key_for(name, _options), do: name

  defp maybe_atom(true, name, _original_name), do: String.to_atom(name)
  defp maybe_atom(_, _name, original_name), do: original_name

  defp empty_container(options) do
    with true <- Keyword.get(options, :maps_as_keywords) do
      []
    else
      _ -> %{}
    end
  end

  defp extract_map(nil, options), do: empty_container(options)
  defp extract_map(map, _), do: map

  defp maps_aggregator(options) do
    with true <- Keyword.get(options, :maps_as_keywords) do
      &[{&2, &3} | &1]
    else
      _ -> &Map.put_new/3
    end
  end

  defp tuples_to_merged_map([], inherited, explicit, _options),
    do: Map.merge(inherited, explicit)

  defp tuples_to_merged_map(
         [{{:yamerl_str, _node_mod, _tag, _loc, "<<"}, val} | rest],
         inherited,
         explicit,
         options
       ) do
    # A later merge key overrides an earlier one.
    inherited = Map.merge(inherited, merge_value(_to_map(val, options)))
    tuples_to_merged_map(rest, inherited, explicit, options)
  end

  defp tuples_to_merged_map([{key, val} | rest], inherited, explicit, options) do
    resolved_key = tuple_key(key, options)

    explicit =
      if Map.has_key?(explicit, resolved_key) do
        explicit
      else
        Map.put(explicit, resolved_key, _to_map(val, options))
      end

    tuples_to_merged_map(rest, inherited, explicit, options)
  end

  defp tuple_key({:yamerl_seq, :yamerl_node_seq, _tag, _loc, _seq, _n} = key, options),
    do: _to_map(key, options)

  # A raw mapping as the key would skip the limits, and hashing it walks its
  # aliased nodes as a tree.
  defp tuple_key({collection, _module, _tag, _loc, _pairs} = key, options)
       when collection in [:yamerl_map, :yaml_elixir_keyword_list],
       do: _to_map(key, options)

  defp tuple_key({_yamler_element, _yamler_node_element, _tag, _loc, name}, options) do
    count_scalar(name, options)
    key_for(name, options)
  end

  defp merge_value(mapping) when is_map(mapping), do: mapping

  # Within one sequence, earlier mappings take precedence over later ones.
  defp merge_value(mappings) when is_list(mappings),
    do: Enum.reduce(mappings, %{}, &merge_mapping/2)

  defp merge_value(_other) do
    raise YamlElixir.ParsingError,
      type: :invalid_merge_value,
      message: "expected merge anchor value to be a map or list of maps"
  end

  defp merge_mapping(mapping, acc) when is_map(mapping), do: Map.merge(mapping, acc)

  defp merge_mapping(_other, _acc) do
    raise YamlElixir.ParsingError,
      type: :invalid_merge_value,
      message: "expected merge anchor value to be a map"
  end
end
