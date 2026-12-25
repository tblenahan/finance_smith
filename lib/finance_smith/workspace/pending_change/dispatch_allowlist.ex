defmodule FinanceSmith.Workspace.PendingChange.DispatchAllowlist do
  @moduledoc """
  Compile-time dispatch allowlist and actor-authorized executor for `PendingChange`.

  Maps allowlisted `{target_resource, action_name}` pairs to static module atoms
  and static parameter key mappings without dynamic `String.to_atom/1` or
  `Module.concat/1`, and executes mutations under the committing human actor's
  Ash policies (never `authorize?: false`).
  """

  alias Ash.Error.Changes.InvalidChanges
  alias Ash.Error.Query.NotFound
  alias FinanceSmith.Banking.BudgetTarget
  alias FinanceSmith.Banking.MetaCategory

  @max_json_depth 16
  @max_json_bytes 16_384

  @allowlisted_resources [
    "FinanceSmith.Banking.BudgetTarget",
    "FinanceSmith.Banking.MetaCategory"
  ]

  @allowlist %{
    {"FinanceSmith.Banking.BudgetTarget", :create} => %{
      module: BudgetTarget,
      target_id: :must_be_nil,
      key_map: %{
        :amount => :amount,
        "amount" => :amount,
        :period_type => :period_type,
        "period_type" => :period_type,
        :meta_category_id => :meta_category_id,
        "meta_category_id" => :meta_category_id
      }
    },
    {"FinanceSmith.Banking.BudgetTarget", :update} => %{
      module: BudgetTarget,
      target_id: :required,
      key_map: %{
        :amount => :amount,
        "amount" => :amount,
        :period_type => :period_type,
        "period_type" => :period_type
      }
    },
    {"FinanceSmith.Banking.BudgetTarget", :destroy} => %{
      module: BudgetTarget,
      target_id: :required,
      key_map: %{}
    },
    {"FinanceSmith.Banking.MetaCategory", :create} => %{
      module: MetaCategory,
      target_id: :must_be_nil,
      key_map: %{
        :name => :name,
        "name" => :name
      }
    },
    {"FinanceSmith.Banking.MetaCategory", :update} => %{
      module: MetaCategory,
      target_id: :required,
      key_map: %{
        :name => :name,
        "name" => :name
      }
    },
    {"FinanceSmith.Banking.MetaCategory", :destroy} => %{
      module: MetaCategory,
      target_id: :required,
      key_map: %{}
    }
  }

  @doc """
  Validates proposal fields against the static dispatch allowlist and plain JSON map rules.
  Returns a list of `{field, message}` error tuples (empty list when valid).
  """
  def validate_proposal(attrs, skip_fields \\ MapSet.new()) when is_map(attrs) do
    []
    |> validate_json_map_field(:proposed_params, Map.get(attrs, :proposed_params), skip_fields)
    |> validate_json_map_field(:diff_preview, Map.get(attrs, :diff_preview), skip_fields)
    |> validate_dispatch_entry(attrs, skip_fields)
    |> Enum.reverse()
  end

  @doc """
  Executes a validated `PendingChange` proposal as `actor` using standard Ash authorization.
  Never passes `authorize?: false`.
  """
  def execute(pending_change, actor) do
    with {:ok, entry} <- fetch_entry(pending_change.target_resource, pending_change.action_name),
         :ok <- verify_target_id(entry.target_id, pending_change.target_id),
         true <- plain_json_map?(pending_change.proposed_params),
         {:ok, params} <- normalize_params(pending_change.proposed_params, entry.key_map) do
      dispatch_action(
        entry.module,
        pending_change.action_name,
        pending_change.target_id,
        params,
        actor
      )
    else
      false ->
        {:error,
         InvalidChanges.exception(
           message: "proposed_params must be a plain JSON-serializable map"
         )}

      {:error, message} when is_binary(message) ->
        {:error, InvalidChanges.exception(message: message)}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Returns `true` when `value` is a plain (non-struct) JSON-serializable map within depth and size limits.
  """
  def plain_json_map?(value) when is_map(value) and not is_struct(value) do
    valid_json_map_entries?(value, 0) and within_encoded_size?(value)
  end

  def plain_json_map?(_value), do: false

  defp validate_json_map_field(errors, field, value, skip_fields) do
    cond do
      MapSet.member?(skip_fields, field) ->
        errors

      is_nil(value) ->
        errors

      plain_json_map?(value) ->
        errors

      true ->
        [{field, "must be a plain JSON-serializable map"} | errors]
    end
  end

  defp validate_dispatch_entry(errors, attrs, skip_fields) do
    target_resource = Map.get(attrs, :target_resource)
    action_name = Map.get(attrs, :action_name)

    cond do
      MapSet.member?(skip_fields, :target_resource) or is_nil(target_resource) ->
        errors

      target_resource not in @allowlisted_resources ->
        [{:target_resource, "resource is not allowlisted for governed changes"} | errors]

      MapSet.member?(skip_fields, :action_name) or is_nil(action_name) ->
        errors

      true ->
        validate_entry_fields(
          errors,
          Map.fetch(@allowlist, {target_resource, action_name}),
          attrs,
          skip_fields
        )
    end
  end

  defp validate_entry_fields(errors, :error, _attrs, _skip_fields) do
    [{:action_name, "action is not allowlisted for target resource"} | errors]
  end

  defp validate_entry_fields(errors, {:ok, entry}, attrs, skip_fields) do
    errors
    |> validate_target_id_field(entry.target_id, Map.get(attrs, :target_id), skip_fields)
    |> validate_allowed_param_keys(entry.key_map, Map.get(attrs, :proposed_params), skip_fields)
  end

  defp validate_target_id_field(errors, expected, target_id, skip_fields) do
    if MapSet.member?(skip_fields, :target_id) do
      errors
    else
      case verify_target_id(expected, target_id) do
        :ok -> errors
        {:error, message} -> [{:target_id, message} | errors]
      end
    end
  end

  defp validate_allowed_param_keys(errors, key_map, proposed_params, skip_fields) do
    if MapSet.member?(skip_fields, :proposed_params) or not plain_map?(proposed_params) do
      errors
    else
      case normalize_params(proposed_params, key_map) do
        {:ok, _normalized} -> errors
        {:error, message} -> [{:proposed_params, message} | errors]
      end
    end
  end

  defp fetch_entry(target_resource, action_name) do
    case Map.fetch(@allowlist, {target_resource, action_name}) do
      {:ok, entry} -> {:ok, entry}
      :error -> {:error, "target resource and action pair is not allowlisted"}
    end
  end

  defp verify_target_id(:must_be_nil, nil), do: :ok

  defp verify_target_id(:must_be_nil, _target_id),
    do: {:error, "must be nil for create proposals"}

  defp verify_target_id(:required, target_id) do
    if valid_uuid?(target_id) do
      :ok
    else
      {:error, "is required and must be a valid UUID for update and destroy proposals"}
    end
  end

  defp valid_uuid?(value) when is_binary(value) do
    match?({:ok, _}, Ash.Type.cast_input(:uuid, value, []))
  end

  defp valid_uuid?(_value), do: false

  defp normalize_params(proposed_params, key_map)
       when is_map(proposed_params) and not is_struct(proposed_params) do
    Enum.reduce_while(proposed_params, {:ok, %{}}, fn {key, val}, {:ok, acc} ->
      case Map.fetch(key_map, key) do
        :error ->
          {:halt, {:error, "contains disallowed parameter key: #{inspect(key)}"}}

        {:ok, atom_key} ->
          put_unique_param(acc, atom_key, val)
      end
    end)
  end

  defp normalize_params(_proposed_params, _key_map) do
    {:error, "must be a plain JSON-serializable map"}
  end

  defp put_unique_param(acc, atom_key, val) do
    if Map.has_key?(acc, atom_key) do
      {:halt, {:error, "contains duplicate parameter key: #{atom_key}"}}
    else
      {:cont, {:ok, Map.put(acc, atom_key, val)}}
    end
  end

  defp dispatch_action(module, :create, nil, params, actor) do
    module
    |> Ash.Changeset.for_create(:create, params, actor: actor)
    |> Ash.create()
  end

  defp dispatch_action(module, :update, target_id, params, actor) do
    with {:ok, record} <- fetch_target(module, target_id, actor) do
      record
      |> Ash.Changeset.for_update(:update, params, actor: actor)
      |> Ash.update()
    end
  end

  defp dispatch_action(module, :destroy, target_id, _params, actor) do
    with {:ok, record} <- fetch_target(module, target_id, actor) do
      case record |> Ash.Changeset.for_destroy(:destroy, %{}, actor: actor) |> Ash.destroy() do
        :ok -> {:ok, record}
        {:ok, destroyed} -> {:ok, destroyed}
        {:error, error} -> {:error, error}
      end
    end
  end

  defp fetch_target(module, target_id, actor) do
    case Ash.get(module, target_id, actor: actor) do
      {:ok, nil} ->
        {:error, NotFound.exception(primary_key: %{id: target_id}, resource: module)}

      {:ok, record} ->
        {:ok, record}

      {:error, error} ->
        {:error, error}
    end
  end

  defp plain_map?(value), do: is_map(value) and not is_struct(value)

  defp valid_json_map_entries?(_map, depth) when depth > @max_json_depth, do: false

  defp valid_json_map_entries?(map, depth) do
    Enum.all?(map, fn {key, val} ->
      valid_json_key?(key) and valid_json_value?(val, depth + 1)
    end)
  end

  defp valid_json_key?(key) when is_binary(key), do: String.valid?(key)
  defp valid_json_key?(key) when is_atom(key), do: not is_nil(key)
  defp valid_json_key?(_key), do: false

  defp valid_json_value?(_val, depth) when depth > @max_json_depth, do: false
  defp valid_json_value?(nil, _depth), do: true
  defp valid_json_value?(val, _depth) when is_boolean(val), do: true
  defp valid_json_value?(val, _depth) when is_integer(val), do: true
  defp valid_json_value?(val, _depth) when is_float(val), do: true
  defp valid_json_value?(val, _depth) when is_binary(val), do: String.valid?(val)
  defp valid_json_value?(val, _depth) when is_atom(val), do: true

  defp valid_json_value?(val, depth) when is_list(val) do
    Enum.all?(val, &valid_json_value?(&1, depth + 1))
  end

  defp valid_json_value?(val, depth) when is_map(val) and not is_struct(val) do
    valid_json_map_entries?(val, depth)
  end

  defp valid_json_value?(_val, _depth), do: false

  defp within_encoded_size?(value) do
    case Jason.encode(value) do
      {:ok, encoded} -> byte_size(encoded) <= @max_json_bytes
      {:error, _} -> false
    end
  end
end
