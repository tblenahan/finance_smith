defmodule FinanceSmith.Workspace.SavedView.Validations.ValidateJsonParams do
  @moduledoc """
  Validates that `:params` is a plain JSON-serializable map within depth and payload size limits.
  """
  use Ash.Resource.Validation

  @max_depth 8
  @max_encoded_bytes 16_384

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :params) do
      nil -> :ok
      params -> validate_payload(params)
    end
  end

  @doc """
  Validates that `params` is a plain JSON-serializable map within depth (8)
  and encoded size (16 KB) limits.
  """
  @spec validate_payload(term()) :: :ok | {:error, keyword()}
  def validate_payload(params) when is_map(params) and not is_struct(params) do
    with :ok <- validate_map(params, 1) do
      validate_encoded_size(params)
    end
  end

  def validate_payload(_other) do
    {:error, field: :params, message: "must be a plain JSON-serializable map"}
  end

  defp validate_map(_map, depth) when depth > @max_depth do
    {:error, field: :params, message: "exceeds maximum nesting depth of #{@max_depth}"}
  end

  defp validate_map(map, depth) do
    Enum.reduce_while(map, :ok, fn {key, value}, :ok ->
      with :ok <- validate_key(key),
           :ok <- validate_value(value, depth) do
        {:cont, :ok}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp validate_list(_list, depth) when depth > @max_depth do
    {:error, field: :params, message: "exceeds maximum nesting depth of #{@max_depth}"}
  end

  defp validate_list([], _depth), do: :ok

  defp validate_list([head | tail], depth) do
    case validate_value(head, depth) do
      :ok -> validate_list(tail, depth)
      {:error, _} = error -> error
    end
  end

  defp validate_list(_improper_tail, _depth) do
    {:error, field: :params, message: "contains an improper list"}
  end

  defp validate_key(key) when is_atom(key), do: :ok

  defp validate_key(key) when is_binary(key) do
    if String.valid?(key) do
      :ok
    else
      {:error, field: :params, message: "contains a non-UTF-8 string key"}
    end
  end

  defp validate_key(_key) do
    {:error, field: :params, message: "map keys must be strings or atoms"}
  end

  defp validate_value(nil, _depth), do: :ok
  defp validate_value(val, _depth) when is_boolean(val), do: :ok
  defp validate_value(val, _depth) when is_integer(val), do: :ok
  defp validate_value(val, _depth) when is_float(val), do: :ok

  defp validate_value(val, _depth) when is_binary(val) do
    if String.valid?(val) do
      :ok
    else
      {:error, field: :params, message: "contains a non-UTF-8 binary value"}
    end
  end

  defp validate_value(val, depth) when is_list(val) do
    validate_list(val, depth + 1)
  end

  defp validate_value(val, depth) when is_map(val) and not is_struct(val) do
    validate_map(val, depth + 1)
  end

  defp validate_value(_val, _depth) do
    {:error, field: :params, message: "contains unsupported non-JSON value"}
  end

  defp validate_encoded_size(params) do
    case Jason.encode(params) do
      {:ok, encoded} when byte_size(encoded) <= @max_encoded_bytes ->
        :ok

      {:ok, _encoded} ->
        {:error,
         field: :params,
         message: "encoded JSON exceeds maximum size of #{@max_encoded_bytes} bytes"}

      {:error, _reason} ->
        {:error, field: :params, message: "must be JSON-serializable"}
    end
  end
end
