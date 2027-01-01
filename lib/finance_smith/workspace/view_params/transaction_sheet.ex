defmodule FinanceSmith.Workspace.ViewParams.TransactionSheet do
  @moduledoc """
  Typed v1 embedded parameter schema for `:transaction_sheet` SavedViews.

  All monetary bounds (`:min_amount`, `:max_amount`) use Plaid-signed USD dollars
  with at most 2 decimal places (`+25.50` = $25.50 outflow/spend, `-100.00` =
  $100.00 inflow/refund).
  """

  use Ash.Resource, data_layer: :embedded

  alias FinanceSmith.Workspace.Types.{SortDirection, TransactionSheetSortBy}

  @max_merchant_query_length 200
  @max_filter_ids_length 100

  @accepted_fields [
    :start_date,
    :end_date,
    :account_ids,
    :category_ids,
    :merchant_query,
    :include_pending,
    :min_amount,
    :max_amount,
    :sort_by,
    :sort_dir
  ]

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept @accepted_fields
      change &__MODULE__.normalize_merchant_query/2
      validate &__MODULE__.validate_date_range/2
      validate &__MODULE__.validate_amount_bounds/2
    end

    update :update do
      primary? true
      require_atomic? false
      accept @accepted_fields
      change &__MODULE__.normalize_merchant_query/2
      validate &__MODULE__.validate_date_range/2
      validate &__MODULE__.validate_amount_bounds/2
    end
  end

  attributes do
    attribute :start_date, :date do
      description "Inclusive lower bound (YYYY-MM-DD) on transaction posted date."
      allow_nil? true
      public? true
    end

    attribute :end_date, :date do
      description "Inclusive upper bound (YYYY-MM-DD) on transaction posted date."
      allow_nil? true
      public? true
    end

    attribute :account_ids, {:array, :uuid} do
      description "Filter to specific Account UUIDs (max 100); empty list includes all accessible accounts."
      allow_nil? false
      default []
      public? true
      constraints max_length: @max_filter_ids_length
    end

    attribute :category_ids, {:array, :uuid} do
      description "Filter to specific MetaCategory UUIDs (max 100); empty list includes all categories."
      allow_nil? false
      default []
      public? true
      constraints max_length: @max_filter_ids_length
    end

    attribute :merchant_query, :string do
      description "Case-insensitive substring search against merchant_name (max 200 chars)."
      allow_nil? true
      public? true
      constraints trim?: true, max_length: @max_merchant_query_length
    end

    attribute :include_pending, :boolean do
      description "When false, excludes pending (unposted) transactions."
      allow_nil? false
      default true
      public? true
    end

    attribute :min_amount, :decimal do
      description "Inclusive lower amount bound as a Plaid-signed USD decimal string (e.g. \"25.50\" = $25.50 outflow/spend, \"-100.00\" = $100.00 inflow/refund; max 2 decimal places)."
      allow_nil? true
      public? true
    end

    attribute :max_amount, :decimal do
      description "Inclusive upper amount bound as a Plaid-signed USD decimal string (e.g. \"25.50\" = $25.50 outflow/spend, \"-100.00\" = $100.00 inflow/refund; max 2 decimal places)."
      allow_nil? true
      public? true
    end

    attribute :sort_by, TransactionSheetSortBy do
      description "Sort column: posted_at, amount, or merchant_name."
      allow_nil? false
      default :posted_at
      public? true
    end

    attribute :sort_dir, SortDirection do
      description "Sort direction: asc or desc."
      allow_nil? false
      default :desc
      public? true
    end
  end

  @doc false
  def normalize_merchant_query(changeset, _opts) do
    case Ash.Changeset.get_attribute(changeset, :merchant_query) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> Ash.Changeset.force_change_attribute(changeset, :merchant_query, nil)
          trimmed -> Ash.Changeset.force_change_attribute(changeset, :merchant_query, trimmed)
        end

      _other ->
        changeset
    end
  end

  @doc false
  def validate_date_range(changeset, _opts) do
    start_date = Ash.Changeset.get_attribute(changeset, :start_date)
    end_date = Ash.Changeset.get_attribute(changeset, :end_date)

    if match?(%Date{}, start_date) and match?(%Date{}, end_date) and
         Date.compare(start_date, end_date) == :gt do
      {:error, field: :end_date, message: "must be on or after start_date"}
    else
      :ok
    end
  end

  @doc false
  def validate_amount_bounds(changeset, _opts) do
    min_amount = Ash.Changeset.get_attribute(changeset, :min_amount)
    max_amount = Ash.Changeset.get_attribute(changeset, :max_amount)

    with :ok <- validate_decimal_precision(min_amount, :min_amount),
         :ok <- validate_decimal_precision(max_amount, :max_amount) do
      if match?(%Decimal{}, min_amount) and match?(%Decimal{}, max_amount) and
           Decimal.compare(min_amount, max_amount) == :gt do
        {:error, field: :max_amount, message: "must be greater than or equal to min_amount"}
      else
        :ok
      end
    end
  end

  @min_decimal_exp -15
  @max_decimal_exp 15
  @max_abs_amount Decimal.new("999999999999.99")

  @doc """
  Validates that a Decimal value (when non-nil) is finite, has a bounded exponent
  and magnitude (`-999999999999.99` to `999999999999.99`), and has at most 2 decimal places.
  """
  @spec validate_decimal_precision(Decimal.t() | nil, atom()) ::
          :ok | {:error, keyword()}
  def validate_decimal_precision(nil, _field), do: :ok

  def validate_decimal_precision(%Decimal{exp: exp} = value, field) do
    cond do
      Decimal.nan?(value) or Decimal.inf?(value) ->
        {:error, field: field, message: "must be a finite decimal amount"}

      not is_integer(exp) or exp > @max_decimal_exp or exp < @min_decimal_exp ->
        {:error,
         field: field,
         message:
           "must be between -999999999999.99 and 999999999999.99 with at most 2 decimal places"}

      Decimal.compare(Decimal.abs(value), @max_abs_amount) == :gt ->
        {:error, field: field, message: "must be between -999999999999.99 and 999999999999.99"}

      true ->
        scaled = Decimal.mult(value, 100)

        if Decimal.equal?(scaled, Decimal.round(scaled, 0)) do
          :ok
        else
          {:error, field: field, message: "must have at most 2 decimal places"}
        end
    end
  end

  def validate_decimal_precision(_other, field) do
    {:error, field: field, message: "must be a decimal amount"}
  end

  @doc """
  Returns the maximum allowed character length for `:merchant_query`.
  """
  @spec max_merchant_query_length() :: pos_integer()
  def max_merchant_query_length, do: @max_merchant_query_length

  @doc """
  Returns the maximum allowed item count for `:account_ids` and `:category_ids`.
  """
  @spec max_filter_ids_length() :: pos_integer()
  def max_filter_ids_length, do: @max_filter_ids_length
end
