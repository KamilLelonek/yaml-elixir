defmodule YamlElixir.Mapper do
  # yamerl resolves every `*alias` to the same shared term, so its output stays
  # as small as the input. Converting that output walks it as a tree and
  # copies an anchored node once per alias, so nested anchors grow the result
  # exponentially ("billion laughs", GHSA-598v-rvxm-fcp8). Every node built
  # here is counted, and the conversion stops with a ParsingError once the
  # count passes the `:max_nodes` limit.
  @default_max_nodes 1_000_000
  @budget_key :__yaml_elixir_node_budget__

  @doc false
  def default_max_nodes, do: @default_max_nodes

  def process(yaml, options) do
    options = put_node_budget(options)
    do_process(yaml, options)
  end

  defp do_process(nil, options), do: empty_container(options)
  defp do_process(yaml, options) when is_list(yaml), do: Enum.map(yaml, &do_process(&1, options))

  defp do_process(yaml, options) do
    yaml
    |> _to_map(options)
    |> extract_map(options)
    |> maybe_merge_anchors(options)
  end

  defp put_node_budget(options) do
    case Keyword.get(options, :max_nodes, @default_max_nodes) do
      :infinity -> Keyword.put(options, @budget_key, nil)
      limit -> Keyword.put(options, @budget_key, {:counters.new(1, []), limit})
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

  defp _to_map(node, options) do
    count_node(options)
    node_to_map(node, options)
  end

  defp node_to_map({:yamerl_doc, document}, options), do: _to_map(document, options)

  defp node_to_map({:yamerl_seq, :yamerl_node_seq, _tag, _loc, seq, _n}, options),
    do: Enum.map(seq, &_to_map(&1, options))

  defp node_to_map({:yamerl_map, :yamerl_node_map, _tag, _loc, map_tuples}, options),
    do: _tuples_to_map(map_tuples, empty_container(options), options)

  defp node_to_map({:yaml_elixir_keyword_list, _module, _tag, _loc, tuples}, options) do
    tuples
    |> _tuples_to_map(empty_container(options), options)
    |> to_keyword_list()
  end

  defp node_to_map(
         {:yamerl_str, :yamerl_node_str, _tag, _loc, <<?:, _::binary>> = element},
         options
       ),
       do: key_for(element, options)

  defp node_to_map({:yamerl_null, :yamerl_node_null, _tag, _loc}, _options), do: nil
  defp node_to_map({:yamerl_null, :yamerl_node_null_json, _tag, _loc}, _options), do: nil
  defp node_to_map({_yamler_element, _yamler_node_element, _tag, _loc, elem}, _options), do: elem

  defp to_keyword_list(map) when is_map(map) do
    for {key, value} <- map,
        do: {key, value}
  end

  defp to_keyword_list(keyword_list), do: keyword_list

  defp _tuples_to_map([], map, _options), do: map

  defp _tuples_to_map([{key, val} | rest], map, options) do
    agregator_module = maps_aggregator(options)

    case key do
      {:yamerl_seq, :yamerl_node_seq, _tag, _log, _seq, _n} ->
        _tuples_to_map(
          rest,
          agregator_module.(map, _to_map(key, options), _to_map(val, options)),
          options
        )

      {_yamler_element, _yamler_node_element, _tag, _log, name} ->
        _tuples_to_map(
          rest,
          agregator_module.(map, key_for(name, options), _to_map(val, options)),
          options
        )
    end
  end

  defp key_for(<<?:, name::binary>> = original_name, options) do
    options
    |> Keyword.get(:atoms)
    |> maybe_atom(name, original_name)
  end

  defp key_for("<<", _options), do: "<<#{System.unique_integer([:positive, :monotonic])}"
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

  defp maybe_merge_anchors(value, options) do
    with true <- Keyword.get(options, :merge_anchors) do
      merge_anchors(value)
    else
      _ -> value
    end
  end

  defp merge_anchors(value) when is_list(value), do: Enum.map(value, &merge_anchors/1)

  defp merge_anchors(map) when is_map(map) do
    map
    |> Enum.reduce(%{}, fn
      {<<"<<", _::binary>>, v}, acc -> acc |> Map.merge(v)
      {k, v}, acc -> acc |> Map.put(k, merge_anchors(v))
    end)
  end

  defp merge_anchors(val), do: val
end
