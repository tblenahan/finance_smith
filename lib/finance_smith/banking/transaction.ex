defmodule FinanceSmith.Banking.Transaction do
  @moduledoc """
  Ledger transactions.

  User-facing reads (`:list`, `:for_chart`) exclude rows whose account is soft-linked
  as a Plaid reconnect duplicate (`account.duplicate_of_id` set). The default `:read`
  action has no duplicate filter so TransactionProcessor and maintenance scripts can
  resolve legacy pending/posted rows until cleanup runs. System writes use
  `authorize?: false` and are unaffected.
  """

  use Ash.Resource,
    domain: FinanceSmith.Banking,
    data_layer: AshPostgres.DataLayer,
    notifiers: [Ash.Notifier.PubSub],
    authorizers: [Ash.Policy.Authorizer]

  import Ash.Expr

  alias FinanceSmith.Banking.TransactionSheetQuery
  alias FinanceSmith.Workspace.Types.{SavedViewScope, SortDirection, TransactionSheetSortBy}

  postgres do
    table "transactions"
    repo FinanceSmith.Repo
    schema "core"

    references do
      reference :account, on_delete: :delete, index?: true
      reference :meta_category, on_delete: :nilify, index?: true
    end

    custom_indexes do
      index [:account_id, :date], name: "transactions_account_id_date_index"
      index [:meta_category_id, :date], name: "transactions_meta_category_id_date_index"

      index [:account_id],
        where: "is_pending = true",
        name: "transactions_pending_by_account_index"

      index [:metadata], using: "GIN", name: "transactions_metadata_gin_index"

      index [:date, :amount], name: "transactions_date_amount_index"

      index [:account_id, :personal_finance_category],
        name: "transactions_account_id_category_index"

      index [:account_id, :personal_finance_category],
        where: "amount > 0",
        name: "transactions_outflow_by_account_category_index"
    end
  end

  actions do
    defaults [:read, :destroy, create: :*]

    update :resolve_pending do
      accept [
        :plaid_transaction_id,
        :amount,
        :date,
        :merchant_name,
        :website,
        :personal_finance_category,
        :meta_category_id,
        :metadata,
        :pending_transaction_id
      ]

      change set_attribute(:is_pending, false)
    end

    read :for_chart do
      description """
      Returns lightweight transaction rows for chart rendering. No pagination —
      caller is responsible for scoping via arguments.

      `date_from` is optional. When omitted (the \"All\" timeframe), the query
      returns all transactions in scope up to the hard row cap of 10,000, sorted
      oldest-first. The chart then spans from the earliest returned transaction
      date to today, giving a view of the full transaction history within the cap.
      """

      argument :date_from, :date, allow_nil?: true
      argument :plaid_item_id, :uuid, allow_nil?: true
      argument :user_id, :uuid, allow_nil?: true

      prepare build(
                select: [:date, :amount, :meta_category_id],
                load: [:meta_category_name],
                sort: [date: :asc],
                limit: 10_000
              )

      filter expr(is_nil(^arg(:date_from)) or date >= ^arg(:date_from))
      filter expr(is_nil(^arg(:plaid_item_id)) or account.plaid_item_id == ^arg(:plaid_item_id))
      filter expr(is_nil(^arg(:user_id)) or account.plaid_item.user_id == ^arg(:user_id))
      filter expr(is_nil(account.duplicate_of_id))
    end

    read :list do
      argument :account_id, :uuid, allow_nil?: true
      argument :plaid_item_id, :uuid, allow_nil?: true
      argument :user_id, :uuid, allow_nil?: true
      argument :date_from, :date, allow_nil?: true
      argument :date_to, :date, allow_nil?: true
      argument :meta_category_id, :uuid, allow_nil?: true
      argument :search, :string, allow_nil?: true

      pagination keyset?: true,
                 countable: true,
                 default_limit: 25,
                 max_page_size: 100,
                 required?: false

      prepare build(
                sort: [date: :desc, inserted_at: :desc],
                load: [:account, :meta_category]
              )

      filter expr(is_nil(^arg(:account_id)) or account_id == ^arg(:account_id))
      filter expr(is_nil(^arg(:plaid_item_id)) or account.plaid_item_id == ^arg(:plaid_item_id))
      filter expr(is_nil(^arg(:user_id)) or account.plaid_item.user_id == ^arg(:user_id))

      filter expr(is_nil(^arg(:date_from)) or date >= ^arg(:date_from))

      filter expr(is_nil(^arg(:date_to)) or date <= ^arg(:date_to))

      filter expr(is_nil(^arg(:meta_category_id)) or meta_category_id == ^arg(:meta_category_id))

      filter expr(
               is_nil(^arg(:search)) or
                 fragment("? ILIKE '%' || ? || '%'", merchant_name, ^arg(:search))
             )

      filter expr(is_nil(account.duplicate_of_id))
    end

    read :sheet do
      description "Offset-paginated transaction sheet read supporting full TransactionSheet filters and sorting."

      argument :start_date, :date, allow_nil?: true
      argument :end_date, :date, allow_nil?: true

      argument :account_ids, {:array, :uuid},
        allow_nil?: false,
        default: [],
        constraints: [max_length: 100]

      argument :category_ids, {:array, :uuid},
        allow_nil?: false,
        default: [],
        constraints: [max_length: 100]

      argument :merchant_query, :string,
        allow_nil?: true,
        constraints: [trim?: true, max_length: 200]

      argument :include_pending, :boolean, allow_nil?: false, default: true
      argument :min_amount, :decimal, allow_nil?: true
      argument :max_amount, :decimal, allow_nil?: true
      argument :sort_by, TransactionSheetSortBy, allow_nil?: false, default: :posted_at
      argument :sort_dir, SortDirection, allow_nil?: false, default: :desc
      argument :scope, SavedViewScope, allow_nil?: false, default: :household

      pagination offset?: true,
                 countable: :by_default,
                 default_limit: 50,
                 max_page_size: 250,
                 required?: true

      prepare FinanceSmith.Banking.Transaction.Preparations.PrepareSheetQuery
    end

    action :query_transactions, :map do
      description "Query transactions visible to the current user (household or personal scope), returning whole-dataset Postgres totals (total_count, total_amount_sum), sparse validated filters, and up to 5 top_rows while rendering the interactive Transaction Sheet UI. SIGN CONVENTION (Plaid USD): POSITIVE amounts (+25.50) are OUTFLOWS / SPENDING (money leaving the account); NEGATIVE amounts (-100.00) are INFLOWS / INCOME / REFUNDS (money entering the account)."

      argument :start_date, :date do
        allow_nil? true
        description "Inclusive lower bound (YYYY-MM-DD) on transaction posted date."
      end

      argument :end_date, :date do
        allow_nil? true
        description "Inclusive upper bound (YYYY-MM-DD) on transaction posted date."
      end

      argument :account_ids, {:array, :uuid} do
        allow_nil? true
        default []
        constraints max_length: 100

        description "Filter to specific Account UUIDs (max 100); empty list includes all accessible accounts."
      end

      argument :category_ids, {:array, :uuid} do
        allow_nil? true
        default []
        constraints max_length: 100

        description "Filter to specific MetaCategory UUIDs (max 100); empty list includes all categories."
      end

      argument :merchant_query, :string do
        allow_nil? true
        constraints trim?: true, max_length: 200
        description "Case-insensitive substring search against merchant_name (max 200 chars)."
      end

      argument :include_pending, :boolean do
        allow_nil? true
        default true
        description "When false, excludes pending (unposted) transactions."
      end

      argument :min_amount, :decimal do
        allow_nil? true

        description "Inclusive lower bound as a Plaid-signed USD decimal string (e.g. \"25.50\" = outflow/spend, \"-100.00\" = inflow/income/refund; max 2 decimal places)."
      end

      argument :max_amount, :decimal do
        allow_nil? true

        description "Inclusive upper bound as a Plaid-signed USD decimal string (e.g. \"25.50\" = outflow/spend, \"-100.00\" = inflow/income/refund; max 2 decimal places)."
      end

      argument :sort_by, TransactionSheetSortBy do
        allow_nil? true
        default :posted_at
        description "Sort column: posted_at, amount, or merchant_name."
      end

      argument :sort_dir, SortDirection do
        allow_nil? true
        default :desc
        description "Sort direction: asc or desc."
      end

      argument :scope, SavedViewScope do
        allow_nil? true
        default :household

        description "Scope of transactions: household (default, all household-visible rows) or personal (actor-owned accounts only)."
      end

      run fn input, context ->
        actor = context.actor
        args = coalesce_sheet_args(input.arguments)

        with {:ok, cent_bounds} <- TransactionSheetQuery.validate_and_convert_bounds(args),
             base_query = build_sheet_base_query(args, cent_bounds, actor),
             {:ok, %{total_count: total_count, total_amount_cents: total_amount_cents}} <-
               Ash.aggregate(
                 base_query,
                 [{:total_count, :count}, {:total_amount_cents, :sum, field: :amount}],
                 actor: actor
               ),
             {:ok, preview_records} <- read_preview_rows(base_query, args, actor) do
          count = total_count || 0
          cents = normalize_cents(total_amount_cents)
          total_amount_sum = TransactionSheetQuery.cents_to_decimal_string(cents)

          {:ok,
           %{
             "summary" => format_query_summary(count, cents, args.scope),
             "total_count" => count,
             "total_amount_sum" => total_amount_sum,
             "scope" => Atom.to_string(args.scope),
             "filters" => TransactionSheetQuery.serialize_sparse_filters(args),
             "top_rows" => Enum.map(preview_records, &format_preview_row/1)
           }}
        end
      end
    end

    action :fetch_transaction_sheet_rows, :map do
      description "App-only paginated and sorted transaction sheet query invoked by the Transaction Sheet MCP App iframe. Returns Plaid-signed USD amounts (+25.50 = outflow/spend, -100.00 = inflow/income/refund)."

      argument :start_date, :date do
        allow_nil? true
        description "Inclusive lower bound (YYYY-MM-DD) on transaction posted date."
      end

      argument :end_date, :date do
        allow_nil? true
        description "Inclusive upper bound (YYYY-MM-DD) on transaction posted date."
      end

      argument :account_ids, {:array, :uuid} do
        allow_nil? true
        default []
        constraints max_length: 100

        description "Filter to specific Account UUIDs (max 100); empty list includes all accessible accounts."
      end

      argument :category_ids, {:array, :uuid} do
        allow_nil? true
        default []
        constraints max_length: 100

        description "Filter to specific MetaCategory UUIDs (max 100); empty list includes all categories."
      end

      argument :merchant_query, :string do
        allow_nil? true
        constraints trim?: true, max_length: 200
        description "Case-insensitive substring search against merchant_name (max 200 chars)."
      end

      argument :include_pending, :boolean do
        allow_nil? true
        default true
        description "When false, excludes pending (unposted) transactions."
      end

      argument :min_amount, :decimal do
        allow_nil? true

        description "Inclusive lower bound as a Plaid-signed USD decimal string (e.g. \"25.50\" = outflow/spend, \"-100.00\" = inflow/income/refund; max 2 decimal places)."
      end

      argument :max_amount, :decimal do
        allow_nil? true

        description "Inclusive upper bound as a Plaid-signed USD decimal string (e.g. \"25.50\" = outflow/spend, \"-100.00\" = inflow/income/refund; max 2 decimal places)."
      end

      argument :sort_by, TransactionSheetSortBy do
        allow_nil? true
        default :posted_at
        description "Sort column: posted_at, amount, or merchant_name."
      end

      argument :sort_dir, SortDirection do
        allow_nil? true
        default :desc
        description "Sort direction: asc or desc."
      end

      argument :scope, SavedViewScope do
        allow_nil? true
        default :household

        description "Scope of transactions: household (default, all household-visible rows) or personal (actor-owned accounts only)."
      end

      argument :page, :integer do
        allow_nil? true
        default 1
        constraints min: 1, max: 10_000
        description "1-indexed page number."
      end

      argument :page_size, :integer do
        allow_nil? true
        default 50
        constraints min: 1, max: 100
        description "Rows per page (min 1, max 100)."
      end

      run fn input, context ->
        actor = context.actor
        args = coalesce_fetch_args(input.arguments)
        offset = (args.page - 1) * args.page_size

        with {:ok, cent_bounds} <- TransactionSheetQuery.validate_and_convert_bounds(args),
             base_query = build_sheet_base_query(args, cent_bounds, actor),
             {:ok, %{total_count: total_count, total_amount_cents: total_amount_cents}} <-
               Ash.aggregate(
                 base_query,
                 [{:total_count, :count}, {:total_amount_cents, :sum, field: :amount}],
                 actor: actor
               ),
             {:ok, records} <- read_sheet_page(base_query, args, args.page_size, offset, actor) do
          count = total_count || 0
          cents = normalize_cents(total_amount_cents)
          rows = Enum.map(records, &format_sheet_row/1)

          total_pages =
            if count == 0, do: 1, else: div(count + args.page_size - 1, args.page_size)

          {:ok,
           %{
             "rows" => rows,
             "page" => args.page,
             "page_size" => args.page_size,
             "total_count" => count,
             "total_pages" => total_pages,
             "total_amount_sum" => TransactionSheetQuery.cents_to_decimal_string(cents),
             "total_amount_cents" => cents,
             "has_prev_page" => args.page > 1,
             "has_next_page" => offset + length(rows) < count,
             "scope" => Atom.to_string(args.scope),
             "sort_by" => Atom.to_string(args.sort_by),
             "sort_dir" => Atom.to_string(args.sort_dir)
           }}
        end
      end
    end
  end

  policies do
    policy action([:query_transactions, :fetch_transaction_sheet_rows]) do
      authorize_if FinanceSmith.Checks.AuthenticatedHouseholdActor
    end

    policy action_type(:read) do
      # User.household_id is allow_nil?: false — every actor always has a
      # household_id. The not-is_nil guard is kept for defensive clarity.
      authorize_if expr(
                     account.plaid_item.user_id == ^actor(:id) or
                       (not is_nil(^actor(:household_id)) and
                          account.plaid_item.user.household_id == ^actor(:household_id))
                   )
    end

    # Writes are system-only. TransactionProcessor / SyncWorker call with
    # authorize?: false and bypass policies entirely. This stanza makes the
    # default-deny posture explicit for any user-facing caller.
    policy action_type([:create, :update, :destroy]) do
      forbid_if always()
    end
  end

  pub_sub do
    module FinanceSmithWeb.Endpoint
    prefix "transaction"

    publish_all :create, ["created"]
    publish :resolve_pending, ["updated"]
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :plaid_transaction_id, :string do
      allow_nil? false
      public? true
    end

    attribute :amount, :integer, public?: true

    attribute :date, :date do
      allow_nil? false
      public? true
    end

    attribute :merchant_name, :string, public?: true

    attribute :personal_finance_category, :string, public?: true

    attribute :website, :string, public?: true

    attribute :pending_transaction_id, :string, public?: true

    attribute :is_pending, :boolean do
      allow_nil? false
      default false
      public? true
    end

    attribute :metadata, :map do
      default %{}
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :account, FinanceSmith.Banking.Account do
      allow_nil? false
      public? true
    end

    belongs_to :meta_category, FinanceSmith.Banking.MetaCategory do
      public? true
    end
  end

  calculations do
    calculate :meta_category_name, :string, expr(meta_category.name)
  end

  identities do
    identity :unique_plaid_id, [:plaid_transaction_id]
  end

  defp coalesce_sheet_args(args) do
    args
    |> Map.put(:account_ids, if(is_nil(args[:account_ids]), do: [], else: args[:account_ids]))
    |> Map.put(:category_ids, if(is_nil(args[:category_ids]), do: [], else: args[:category_ids]))
    |> Map.put(
      :include_pending,
      if(is_nil(args[:include_pending]), do: true, else: args[:include_pending])
    )
    |> Map.put(:sort_by, args[:sort_by] || :posted_at)
    |> Map.put(:sort_dir, args[:sort_dir] || :desc)
    |> Map.put(:scope, args[:scope] || :household)
  end

  defp coalesce_fetch_args(args) do
    args
    |> coalesce_sheet_args()
    |> Map.put(:page, args[:page] || 1)
    |> Map.put(:page_size, args[:page_size] || 50)
  end

  defp build_sheet_base_query(args, cent_bounds, actor) do
    filter_params = Map.merge(args, cent_bounds)

    __MODULE__
    |> Ash.Query.new()
    |> TransactionSheetQuery.apply_filters(filter_params, actor)
  end

  defp read_preview_rows(base_query, args, actor) do
    base_query
    |> TransactionSheetQuery.apply_sort(args.sort_by, args.sort_dir)
    |> Ash.Query.select([:id, :date, :merchant_name, :amount, :is_pending])
    |> Ash.Query.limit(5)
    |> Ash.Query.offset(0)
    |> Ash.read(actor: actor)
  end

  defp read_sheet_page(base_query, args, page_size, offset, actor) do
    base_query
    |> TransactionSheetQuery.apply_sort(args.sort_by, args.sort_dir)
    |> Ash.Query.load([:account, :meta_category])
    |> Ash.Query.limit(page_size)
    |> Ash.Query.offset(offset)
    |> Ash.read(actor: actor)
  end

  defp normalize_cents(nil), do: 0
  defp normalize_cents(cents) when is_integer(cents), do: cents

  defp normalize_cents(%Decimal{} = value) do
    value |> Decimal.round(0) |> Decimal.to_integer()
  end

  defp format_query_summary(count, cents, scope) when cents > 0 do
    abs_str = TransactionSheetQuery.cents_to_decimal_string(cents)

    "Matched #{count} transactions (#{scope} scope): net OUTFLOW/SPEND of $#{abs_str} " <>
      "(Plaid-signed +#{abs_str} USD; positive = outflow/spend, negative = inflow/income/refund)."
  end

  defp format_query_summary(count, cents, scope) when cents < 0 do
    abs_str = TransactionSheetQuery.cents_to_decimal_string(abs(cents))

    "Matched #{count} transactions (#{scope} scope): net INFLOW/INCOME of $#{abs_str} " <>
      "(Plaid-signed -#{abs_str} USD; positive = outflow/spend, negative = inflow/income/refund)."
  end

  defp format_query_summary(count, _cents, scope) do
    "Matched #{count} transactions (#{scope} scope): net $0.00 " <>
      "(Plaid-signed 0.00 USD; positive = outflow/spend, negative = inflow/income/refund)."
  end

  defp format_preview_row(txn) do
    %{
      "posted_at" => Date.to_iso8601(txn.date),
      "merchant_name" => txn.merchant_name,
      "amount" => TransactionSheetQuery.cents_to_decimal_string(txn.amount)
    }
  end

  defp format_sheet_row(txn) do
    %{
      "id" => txn.id,
      "posted_at" => Date.to_iso8601(txn.date),
      "merchant_name" => txn.merchant_name,
      "amount" => TransactionSheetQuery.cents_to_decimal_string(txn.amount),
      "amount_cents" => normalize_cents(txn.amount),
      "is_pending" => txn.is_pending,
      "account_id" => txn.account_id,
      "account_name" => txn.account && txn.account.name,
      "account_mask" => txn.account && txn.account.mask,
      "category_id" => txn.meta_category_id,
      "category_name" => txn.meta_category && txn.meta_category.name
    }
  end
end
