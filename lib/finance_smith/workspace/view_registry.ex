defmodule FinanceSmith.Workspace.ViewRegistry do
  @moduledoc """
  Registry mapping `SavedView` `template_id` atoms to their typed embedded
  parameter schema module and current schema version.

  Registered templates (currently `:transaction_sheet`) are strictly validated,
  normalized into canonical JSON-safe maps, and upcast sequentially on read.
  Unregistered templates fall back to `ValidateJsonParams` so existing generic
  JSON views continue to work without regression.
  """

  alias FinanceSmith.Workspace.SavedView.Validations.ValidateJsonParams
  alias FinanceSmith.Workspace.Types.SavedViewTemplateId
  alias FinanceSmith.Workspace.ViewParams.TransactionSheet

  @registry %{
    transaction_sheet: {TransactionSheet, 1}
  }

  @legacy_v0_renames %{
    "date_from" => "start_date",
    "date_to" => "end_date",
    "search" => "merchant_query"
  }

  @doc """
  Returns `true` when `template_id` has a registered typed parameter schema.
  """
  @spec registered?(atom()) :: boolean()
  def registered?(template_id), do: Map.has_key?(@registry, template_id)

  @doc """
  Returns the current schema version for `template_id` (defaults to `1` for untyped templates).
  """
  @spec current_version(atom()) :: pos_integer()
  def current_version(template_id) do
    case Map.get(@registry, template_id) do
      {_param_mod, version} -> version
      nil -> 1
    end
  end

  @doc """
  Validates and normalizes raw `params` for `template_id` into a JSON-safe map.

  Registered templates reject unknown keys and duplicate atom/string keys, cast
  through their embedded Ash resource, and serialize to a canonical string-keyed map.
  Unregistered templates delegate directly to `ValidateJsonParams.validate_payload/1`.
  """
  @spec validate_and_normalize(atom(), term()) :: {:ok, map()} | {:error, keyword()}
  def validate_and_normalize(template_id, raw_params) do
    with :ok <- ValidateJsonParams.validate_payload(raw_params) do
      case Map.get(@registry, template_id) do
        {param_mod, _version} ->
          validate_registered(template_id, param_mod, raw_params)

        nil ->
          {:ok, raw_params}
      end
    end
  end

  @doc """
  Pure recursive pipeline that sequentially upgrades `params` from `from_version`
  to `current_version(template_id)` one step at a time.

  Accepts optional `opts` for deterministic multi-hop unit testing:
  - `:target_version` — override the target version integer
  - `:step_fun` — 3-arity function `(template_id, version, params) -> next_params`
  """
  @spec upcast(atom(), integer(), map(), keyword()) :: map()
  def upcast(template_id, from_version, params, opts \\ [])
      when is_integer(from_version) and is_map(params) do
    target_version = Keyword.get(opts, :target_version, current_version(template_id))
    step_fun = Keyword.get(opts, :step_fun, &upcast_step/3)
    do_upcast(template_id, from_version, target_version, params, step_fun)
  end

  @doc """
  Upcasts `raw_params` from `schema_version` to the current version and casts
  registered templates into their typed embedded struct.
  """
  @spec hydrate(atom(), integer() | nil, map() | nil) ::
          {:ok, struct() | map()} | {:error, term()}
  def hydrate(template_id, schema_version, raw_params) do
    upcasted = upcast(template_id, schema_version || 1, raw_params || %{})

    case Map.get(@registry, template_id) do
      {param_mod, _version} -> cast_embedded(param_mod, upcasted)
      nil -> {:ok, upcasted}
    end
  end

  @doc """
  Returns JSON-serializable schema metadata for all `SavedViewTemplateId` values,
  introspecting compiled embedded Ash resource attributes for registered templates.
  """
  @spec describe_schemas() :: map()
  def describe_schemas do
    Map.new(SavedViewTemplateId.values(), fn template_id ->
      {Atom.to_string(template_id), describe_template(template_id)}
    end)
  end

  defp do_upcast(_template_id, version, target_version, params, _step_fun)
       when version >= target_version do
    params
  end

  defp do_upcast(template_id, version, target_version, params, step_fun) do
    next_params = step_fun.(template_id, version, params)
    do_upcast(template_id, version + 1, target_version, next_params, step_fun)
  end

  defp upcast_step(:transaction_sheet, 0, params) do
    string_keyed =
      Map.new(params, fn
        {k, v} when is_atom(k) -> {Atom.to_string(k), v}
        {k, v} -> {k, v}
      end)

    string_keyed
    |> rename_legacy_keys(@legacy_v0_renames)
    |> upcast_legacy_category()
    |> upcast_legacy_sort_by()
  end

  defp upcast_step(_template_id, _version, params), do: params

  defp rename_legacy_keys(map, renames) do
    Enum.reduce(renames, map, fn {old_key, new_key}, acc ->
      case Map.pop(acc, old_key) do
        {nil, updated} -> updated
        {val, updated} -> Map.put_new(updated, new_key, val)
      end
    end)
  end

  defp upcast_legacy_category(map) do
    case Map.pop(map, "category") do
      {nil, updated} -> updated
      {val, updated} when is_binary(val) -> Map.put_new(updated, "category_ids", [val])
      {val, updated} -> Map.put_new(updated, "category_ids", val)
    end
  end

  defp upcast_legacy_sort_by(%{"sort_by" => "date"} = map) do
    Map.put(map, "sort_by", "posted_at")
  end

  defp upcast_legacy_sort_by(map), do: map

  defp validate_registered(template_id, param_mod, raw_params) do
    allowed_fields =
      param_mod
      |> Ash.Resource.Info.public_attributes()
      |> Enum.map(& &1.name)
      |> MapSet.new()

    allowed_strings = MapSet.new(allowed_fields, &Atom.to_string/1)

    with {:ok, string_keyed} <- normalize_and_check_keys(template_id, allowed_strings, raw_params),
         {:ok, struct} <- cast_embedded(param_mod, string_keyed),
         canonical <- serialize_struct(struct, allowed_fields),
         :ok <- ValidateJsonParams.validate_payload(canonical) do
      {:ok, canonical}
    end
  end

  defp normalize_and_check_keys(template_id, allowed_strings, raw_params) do
    {normalized, unknown, duplicates} =
      Enum.reduce(raw_params, {%{}, [], []}, fn {key, value}, {acc, unk, dup} ->
        string_key = if is_atom(key), do: Atom.to_string(key), else: key

        cond do
          not MapSet.member?(allowed_strings, string_key) ->
            {acc, [string_key | unk], dup}

          Map.has_key?(acc, string_key) ->
            {acc, unk, [string_key | dup]}

          true ->
            {Map.put(acc, string_key, value), unk, dup}
        end
      end)

    cond do
      unknown != [] ->
        keys = unknown |> Enum.sort() |> Enum.join(", ")

        {:error,
         field: :params, message: "contains unknown parameter key(s) for #{template_id}: #{keys}"}

      duplicates != [] ->
        keys = duplicates |> Enum.sort() |> Enum.join(", ")
        {:error, field: :params, message: "contains duplicate parameter key(s): #{keys}"}

      true ->
        {:ok, normalized}
    end
  end

  defp cast_embedded(param_mod, string_keyed_params) do
    param_mod
    |> Ash.Changeset.for_create(:create, string_keyed_params)
    |> Ash.create()
    |> case do
      {:ok, struct} ->
        {:ok, struct}

      {:error, error} ->
        {:error, field: :params, message: format_cast_error(error)}
    end
  end

  defp format_cast_error(%Ash.Error.Invalid{errors: errors}) when errors != [] do
    errors
    |> Enum.map_join("; ", fn err ->
      field = Map.get(err, :field)
      message = Exception.message(err)
      if field, do: "#{field}: #{message}", else: message
    end)
  end

  defp format_cast_error(error), do: Exception.message(error)

  defp serialize_struct(struct, allowed_fields) do
    Map.new(allowed_fields, fn field ->
      {Atom.to_string(field), serialize_value(Map.get(struct, field))}
    end)
  end

  defp serialize_value(nil), do: nil
  defp serialize_value(%Date{} = date), do: Date.to_iso8601(date)
  defp serialize_value(%Decimal{} = decimal), do: Decimal.to_string(decimal, :normal)
  defp serialize_value(value) when is_boolean(value), do: value
  defp serialize_value(value) when is_atom(value), do: Atom.to_string(value)
  defp serialize_value(value) when is_list(value), do: Enum.map(value, &serialize_value/1)
  defp serialize_value(value), do: value

  defp describe_template(template_id) do
    case Map.get(@registry, template_id) do
      {param_mod, version} ->
        fields =
          param_mod
          |> Ash.Resource.Info.public_attributes()
          |> Enum.map(&describe_attribute/1)

        %{
          "current_version" => version,
          "typed" => true,
          "fields" => fields
        }

      nil ->
        %{
          "current_version" => 1,
          "typed" => false,
          "fields" => []
        }
    end
  end

  defp describe_attribute(attr) do
    {type_name, enum_values} = describe_type(attr.type)

    %{
      "name" => Atom.to_string(attr.name),
      "type" => type_name,
      "allow_nil" => attr.allow_nil?,
      "default" => describe_default(attr.default),
      "enum_values" => enum_values,
      "description" => attr.description
    }
  end

  defp describe_type(Ash.Type.Date), do: {"date", nil}
  defp describe_type(Ash.Type.String), do: {"string", nil}
  defp describe_type(Ash.Type.Boolean), do: {"boolean", nil}
  defp describe_type(Ash.Type.Decimal), do: {"decimal", nil}
  defp describe_type(Ash.Type.UUID), do: {"uuid", nil}

  defp describe_type({:array, inner}) do
    {inner_name, enum_values} = describe_type(inner)
    {"array<#{inner_name}>", enum_values}
  end

  defp describe_type(mod) when is_atom(mod) do
    if function_exported?(mod, :values, 0) do
      {"enum", Enum.map(mod.values(), &Atom.to_string/1)}
    else
      {inspect(mod), nil}
    end
  end

  defp describe_default(fun) when is_function(fun, 0), do: serialize_value(fun.())
  defp describe_default(value), do: serialize_value(value)
end
