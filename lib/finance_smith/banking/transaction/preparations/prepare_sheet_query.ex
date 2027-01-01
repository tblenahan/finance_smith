defmodule FinanceSmith.Banking.Transaction.Preparations.PrepareSheetQuery do
  @moduledoc """
  Applies `TransactionSheet` filters, Decimal-to-cents amount bounds, sorting,
  and UI relationship loads to `Transaction`'s `:sheet` read action.
  """
  use Ash.Resource.Preparation

  alias FinanceSmith.Banking.TransactionSheetQuery

  @impl true
  def prepare(query, _opts, context) do
    args = %{
      start_date: Ash.Query.get_argument(query, :start_date),
      end_date: Ash.Query.get_argument(query, :end_date),
      account_ids: Ash.Query.get_argument(query, :account_ids) || [],
      category_ids: Ash.Query.get_argument(query, :category_ids) || [],
      merchant_query: Ash.Query.get_argument(query, :merchant_query),
      include_pending: Ash.Query.get_argument(query, :include_pending),
      min_amount: Ash.Query.get_argument(query, :min_amount),
      max_amount: Ash.Query.get_argument(query, :max_amount),
      sort_by: Ash.Query.get_argument(query, :sort_by) || :posted_at,
      sort_dir: Ash.Query.get_argument(query, :sort_dir) || :desc,
      scope: Ash.Query.get_argument(query, :scope) || :household
    }

    case TransactionSheetQuery.validate_and_convert_bounds(args) do
      {:ok, cent_bounds} ->
        filter_params = Map.merge(args, cent_bounds)

        query
        |> TransactionSheetQuery.apply_filters(filter_params, context.actor)
        |> TransactionSheetQuery.apply_sort(args.sort_by, args.sort_dir)
        |> Ash.Query.load([:account, :meta_category])

      {:error, error} ->
        Ash.Query.add_error(query, error)
    end
  end
end
