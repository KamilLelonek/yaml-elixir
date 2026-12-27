defmodule YamlElixir do
  alias YamlElixir.Mapper

  @yamerl_options [
    detailed_constr: true,
    str_node_as_binary: true,
    keep_duplicate_keys: true
  ]

  def read_all_from_file!(path, options \\ []) do
    case read_all_from_file(path, options) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  def read_all_from_file(path, options \\ []), do: do_read(:file, path, options)

  def read_from_file!(path, options \\ []) do
    case read_from_file(path, options) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  def read_from_file(path, options \\ []),
    do: do_read(:file, path, Keyword.put(options, :one_result, true))

  def read_all_from_string!(string, options \\ []) do
    case read_all_from_string(string, options) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  def read_all_from_string(string, options \\ []), do: do_read(:string, string, options)

  def read_from_string!(string, options \\ []) do
    case read_from_string(string, options) do
      {:ok, result} -> result
      {:error, error} -> raise error
    end
  end

  def read_from_string(string, options \\ []),
    do: do_read(:string, string, Keyword.put(options, :one_result, true))

  defp do_read(type, source, options) do
    validate_limit!(options, :max_nodes)
    validate_limit!(options, :max_scalar_bytes)
    safe_read(type, source, options)
  end

  defp safe_read(type, source, options) do
    {:ok, prepare_and_read(type, source, options)}
  catch
    {:yamerl_exception, [{_, _, message, _, _, :file_open_failure, _, _}]} ->
      {:error, %YamlElixir.FileNotFoundError{message: List.to_string(message)}}

    {:yamerl_exception, [error | _]} ->
      {:error, YamlElixir.ParsingError.from_yamerl(error)}

    :error, %YamlElixir.ParsingError{} = error ->
      {:error, error}

    _, _ ->
      {:error, %YamlElixir.ParsingError{message: "malformed yaml"}}
  end

  defp validate_limit!(options, name) do
    case Keyword.fetch(options, name) do
      :error ->
        :ok

      {:ok, :infinity} ->
        :ok

      {:ok, limit} when is_integer(limit) and limit > 0 ->
        :ok

      {:ok, other} ->
        raise ArgumentError,
              "expected #{inspect(name)} to be a positive integer or :infinity, got: #{inspect(other)}"
    end
  end

  # Without aliases a document has at most about one node for every two bytes
  # of input, so the default limit grows with the input and only alias
  # expansion can reach it. A decoded scalar takes at most 1.5 times its bytes
  # in the input, so twice the input size is safe for the scalar limit.
  defp put_default_limits(options, type, source) do
    size = input_size(type, source)

    options
    |> Keyword.put_new(:max_nodes, max(Mapper.default_max_nodes(), size))
    |> Keyword.put_new(:max_scalar_bytes, max(Mapper.default_max_scalar_bytes(), 2 * size))
  end

  defp input_size(:string, string) when is_binary(string), do: byte_size(string)

  defp input_size(:file, path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size
      {:error, _reason} -> 0
    end
  end

  defp input_size(_type, _source), do: 0

  defp prepare_and_read(type, source, options) do
    ensure_yamerl_started()

    options
    |> put_default_limits(type, source)
    |> merge_options()
    |> read(type, source)
  end

  defp read(options, type, source) do
    type
    |> yamerl_constr(source, options)
    |> extract_data(options)
    |> Mapper.process(options)
  end

  defp merge_options(options), do: Keyword.merge(options, @yamerl_options)

  defp yamerl_constr(:file, path, options), do: :yamerl_constr.file(path, options)
  defp yamerl_constr(:string, data, options), do: :yamerl_constr.string(data, options)

  defp extract_data(data, options) do
    options
    |> Keyword.get(:one_result)
    |> maybe_take_last(data)
  end

  defp maybe_take_last(true, data), do: List.last(data)
  defp maybe_take_last(_, data), do: data

  defp ensure_yamerl_started, do: Application.start(:yamerl)
end
