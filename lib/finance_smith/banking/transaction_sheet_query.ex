defmodule FinanceSmith.Banking.TransactionSheetQuery do
  @moduledoc """
  Shared pure `Ash.Query` filter, sort, Decimal-to-cents conversion, and LIKE
  escaping helpers used by both `Transaction`'s `:sheet` read action (LiveView)
  and `:query_transactions` generic action (AshAi MCP tool).

  All amount bounds and formatted outputs follow Plaid's sign convention in USD:
  positive values represent outflow/spend and negative values represent inflow/refund.
  """

  alias FinanceSmith.Workspace.ViewParams.TransactionSheet

  require Ash.Query

  @doc """
  Validates date and Plaid-signed Decimal dollar bounds and returns integer
  cent bounds (`%{min_amount_cents: ..., max_amount_cents: ...}`).
  """
  @spec validate_and_convert_bounds(map()) ::
          {:ok, %{min_amount_cents: integer() | nil, max_amount_cents: integer() | nil}}
          | {:error, Exception.t()}
  def validate_and_convert_bounds(args) do
    with :ok <- validate_date_order(args[:start_date], args[:end_date]),
         {:ok, min_cents} <- decimal_dollars_to_cents(args[:min_amount], :min_amount),
         {:ok, max_cents} <- decimal_dollars_to_cents(args[:max_amount], :max_amount),
         :ok <- validate_cent_order(min_cents, max_cents) do
      {:ok, %{min_amount_cents: min_cents, max_amount_cents: max_cents}}
    end
  end

  @doc """
  Converts a Plaid-signed USD `Decimal` amount (at most 2 decimal places) to integer cents.
  """
  @spec decimal_dollars_to_cents(Decimal.t() | nil, atom()) ::
          {:ok, integer() | nil} | {:error, Exception.t()}
  def decimal_dollars_to_cents(value, field \\ :amount)
  def decimal_dollars_to_cents(nil, _field), do: {:ok, nil}

  def decimal_dollars_to_cents(%Decimal{} = value, field) do
    case TransactionSheet.validate_decimal_precision(value, field) do
      :ok ->
        cents = value |> Decimal.mult(100) |> Decimal.round(0) |> Decimal.to_integer()
        {:ok, cents}

      {:error, opts} ->
        {:error,
         Ash.Error.Changes.InvalidArgument.exception(
           field: Keyword.fetch!(opts, :field),
           message: Keyword.fetch!(opts, :message)
         )}
    end
  end

  def decimal_dollars_to_cents(_other, field) do
    {:error,
     Ash.Error.Changes.InvalidArgument.exception(
       field: field,
       message: "must be a decimal amount"
     )}
  end

  @doc """
  Formats Plaid-signed integer cents as an exact two-decimal USD dollar string.
  """
  @spec cents_to_decimal_string(integer() | Decimal.t() | nil) :: String.t()
  def cents_to_decimal_string(nil), do: "0.00"
  def cents_to_decimal_string(0), do: "0.00"

  def cents_to_decimal_string(%Decimal{} = value) do
    value |> Decimal.round(0) |> Decimal.to_integer() |> cents_to_decimal_string()
  end

  def cents_to_decimal_string(cents) when is_integer(cents) do
    sign = if cents < 0, do: "-", else: ""
    abs_cents = abs(cents)
    dollars = div(abs_cents, 100)
    remainder = abs_cents |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{sign}#{dollars}.#{remainder}"
  end

  @doc """
  Escapes SQL `LIKE`/`ILIKE` wildcard characters (`\\`, `%`, `_`).
  """
  @spec escape_like(String.t()) :: String.t()
  def escape_like(value) when is_binary(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  @doc """
  Applies duplicate-account exclusion, `:personal`/`:household` scope filtering,
  and `TransactionSheet` filters to an `Ash.Query`.
  """
  @spec apply_filters(Ash.Query.t(), map(), map() | nil) :: Ash.Query.t()
  def apply_filters(query, params, actor) do
    query
    |> Ash.Query.filter(is_nil(account.duplicate_of_id))
    |> filter_scope(params[:scope], actor)
    |> filter_start_date(params[:start_date])
    |> filter_end_date(params[:end_date])
    |> filter_account_ids(params[:account_ids])
    |> filter_category_ids(params[:category_ids])
    |> filter_merchant_query(params[:merchant_query])
    |> filter_include_pending(params[:include_pending])
    |> filter_min_amount(params[:min_amount_cents])
    |> filter_max_amount(params[:max_amount_cents])
  end

  @doc """
  Applies deterministic sorting with stable tie-breakers matching `TransactionSheet` sort enums.
  """
  @spec apply_sort(Ash.Query.t(), atom() | nil, atom() | nil) :: Ash.Query.t()
  def apply_sort(query, sort_by, sort_dir) do
    dir = if sort_dir == :asc, do: :asc, else: :desc

    sorts =
      case sort_by do
        :amount -> [{:amount, dir}, {:date, :desc}, {:id, :asc}]
        :merchant_name -> [{:merchant_name, dir}, {:date, :desc}, {:id, :asc}]
        _posted_at -> [{:date, dir}, {:inserted_at, dir}, {:id, :asc}]
      end

    Ash.Query.sort(query, sorts)
  end

  @doc """
  Serializes `TransactionSheet` filter/sort arguments into a sparse, JSON-safe
  string-keyed map, omitting `nil` and empty-list values so non-strict MCP JSON
  schemas (`strict?: false`) accept the map cleanly.
  """
  @spec serialize_sparse_filters(map()) :: map()
  def serialize_sparse_filters(args) when is_map(args) do
    include_pending =
      case Map.get(args, :include_pending) do
        false -> false
        _ -> true
      end

    %{
      "include_pending" => include_pending,
      "sort_by" => args |> Map.get(:sort_by, :posted_at) |> serialize_enum(:posted_at),
      "sort_dir" => args |> Map.get(:sort_dir, :desc) |> serialize_enum(:desc)
    }
    |> put_date("start_date", Map.get(args, :start_date))
    |> put_date("end_date", Map.get(args, :end_date))
    |> put_non_empty_list("account_ids", Map.get(args, :account_ids))
    |> put_non_empty_list("category_ids", Map.get(args, :category_ids))
    |> put_non_empty_string("merchant_query", Map.get(args, :merchant_query))
    |> put_decimal("min_amount", Map.get(args, :min_amount))
    |> put_decimal("max_amount", Map.get(args, :max_amount))
  end

  defp serialize_enum(val, _default) when is_atom(val) and not is_nil(val),
    do: Atom.to_string(val)

  defp serialize_enum(val, _default) when is_binary(val) and val != "", do: val
  defp serialize_enum(_val, default), do: Atom.to_string(default)

  defp put_date(map, key, %Date{} = date), do: Map.put(map, key, Date.to_iso8601(date))
  defp put_date(map, _key, _other), do: map

  defp put_non_empty_list(map, key, [_ | _] = list), do: Map.put(map, key, list)
  defp put_non_empty_list(map, _key, _other), do: map

  defp put_non_empty_string(map, key, value) when is_binary(value) do
    case String.trim(value) do
      "" -> map
      trimmed -> Map.put(map, key, trimmed)
    end
  end

  defp put_non_empty_string(map, _key, _other), do: map

  defp put_decimal(map, key, %Decimal{} = value),
    do: Map.put(map, key, Decimal.to_string(value, :normal))

  defp put_decimal(map, _key, _other), do: map

  defp validate_date_order(%Date{} = start_date, %Date{} = end_date) do
    if Date.compare(start_date, end_date) == :gt do
      {:error,
       Ash.Error.Changes.InvalidArgument.exception(
         field: :end_date,
         message: "must be on or after start_date"
       )}
    else
      :ok
    end
  end

  defp validate_date_order(_start_date, _end_date), do: :ok

  defp validate_cent_order(min_cents, max_cents)
       when is_integer(min_cents) and is_integer(max_cents) and min_cents > max_cents do
    {:error,
     Ash.Error.Changes.InvalidArgument.exception(
       field: :max_amount,
       message: "must be greater than or equal to min_amount"
     )}
  end

  defp validate_cent_order(_min_cents, _max_cents), do: :ok

  defp filter_scope(query, :personal, %{id: actor_id}) when is_binary(actor_id) do
    Ash.Query.filter(query, account.plaid_item.user_id == ^actor_id)
  end

  defp filter_scope(query, _scope, _actor), do: query

  defp filter_start_date(query, %Date{} = start_date) do
    Ash.Query.filter(query, date >= ^start_date)
  end

  defp filter_start_date(query, _), do: query

  defp filter_end_date(query, %Date{} = end_date) do
    Ash.Query.filter(query, date <= ^end_date)
  end

  defp filter_end_date(query, _), do: query

  defp filter_account_ids(query, [_ | _] = account_ids) do
    Ash.Query.filter(query, account_id in ^account_ids)
  end

  defp filter_account_ids(query, _), do: query

  defp filter_category_ids(query, [_ | _] = category_ids) do
    Ash.Query.filter(query, meta_category_id in ^category_ids)
  end

  defp filter_category_ids(query, _), do: query

  defp filter_merchant_query(query, merchant_query) when is_binary(merchant_query) do
    case String.trim(merchant_query) do
      "" ->
        query

      trimmed ->
        pattern = "%#{escape_like(trimmed)}%"
        Ash.Query.filter(query, fragment("? ILIKE ? ESCAPE '\\'", merchant_name, ^pattern))
    end
  end

  defp filter_merchant_query(query, _), do: query

  defp filter_include_pending(query, false) do
    Ash.Query.filter(query, is_pending == false)
  end

  defp filter_include_pending(query, _), do: query

  defp filter_min_amount(query, min_cents) when is_integer(min_cents) do
    Ash.Query.filter(query, amount >= ^min_cents)
  end

  defp filter_min_amount(query, _), do: query

  defp filter_max_amount(query, max_cents) when is_integer(max_cents) do
    Ash.Query.filter(query, amount <= ^max_cents)
  end

  defp filter_max_amount(query, _), do: query
end
