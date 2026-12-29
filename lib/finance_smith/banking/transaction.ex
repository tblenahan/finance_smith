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
      description "Query transactions visible to the current user with bounded pagination (default limit 25, max 100) plus whole-dataset Postgres totals (total_count, total_amount_sum). Amounts use Plaid-signed USD dollars (+25.50 = $25.50 outflow/spend, -100.00 = $100.00 inflow/refund)."

      argument :start_date, :date do
        allow_nil? true
        description "Inclusive lower bound (YYYY-MM-DD) on transaction posted date."
      end

      argument :end_date, :date do
        allow_nil? true
        description "Inclusive upper bound (YYYY-MM-DD) on transaction posted date."
      end

      argument :account_ids, {:array, :uuid} do
        allow_nil? false
        default []
        constraints max_length: 100

        description "Filter to specific Account UUIDs (max 100); empty list includes all accessible accounts."
      end

      argument :category_ids, {:array, :uuid} do
        allow_nil? false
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
        allow_nil? false
        default true
        description "When false, excludes pending (unposted) transactions."
      end

      argument :min_amount, :decimal do
        allow_nil? true

        description "Inclusive lower bound in Plaid-signed USD dollars (+25.50 = outflow, -100.00 = inflow; max 2 decimal places)."
      end

      argument :max_amount, :decimal do
        allow_nil? true

        description "Inclusive upper bound in Plaid-signed USD dollars (+25.50 = outflow, -100.00 = inflow; max 2 decimal places)."
      end

      argument :sort_by, TransactionSheetSortBy do
        allow_nil? false
        default :posted_at
        description "Sort column: posted_at, amount, or merchant_name."
      end

      argument :sort_dir, SortDirection do
        allow_nil? false
        default :desc
        description "Sort direction: asc or desc."
      end

      argument :scope, SavedViewScope do
        allow_nil? false
        default :household

        description "Scope of transactions: household (default, all household-visible rows) or personal (actor-owned accounts only)."
      end

      argument :limit, :integer do
        allow_nil? false
        default 25
        constraints min: 1
        description "Maximum rows returned for this page (clamped to 100)."
      end

      argument :offset, :integer do
        allow_nil? false
        default 0
        constraints min: 0
        description "Zero-based row offset for paging through results."
      end

      run fn input, context ->
        actor = context.actor
        args = input.arguments
        effective_limit = min(args.limit, 100)

        with {:ok, cent_bounds} <- TransactionSheetQuery.validate_and_convert_bounds(args),
             base_query = build_sheet_base_query(args, cent_bounds, actor),
             {:ok, %{total_count: total_count, total_amount_cents: total_amount_cents}} <-
               Ash.aggregate(
                 base_query,
                 [{:total_count, :count}, {:total_amount_cents, :sum, field: :amount}],
                 actor: actor
               ),
             {:ok, records} <- read_sheet_page(base_query, args, effective_limit, actor) do
          count = total_count || 0
          rows = Enum.map(records, &format_query_row/1)

          {:ok,
           %{
             "rows" => rows,
             "total_count" => count,
             "total_amount_sum" =>
               TransactionSheetQuery.cents_to_decimal_string(total_amount_cents || 0),
             "limit" => effective_limit,
             "offset" => args.offset,
             "has_next_page" => args.offset + length(rows) < count
           }}
        end
      end
    end
  end

  policies do
    policy action(:query_transactions) do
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

  defp build_sheet_base_query(args, cent_bounds, actor) do
    filter_params = Map.merge(args, cent_bounds)

    __MODULE__
    |> Ash.Query.new()
    |> TransactionSheetQuery.apply_filters(filter_params, actor)
  end

  defp read_sheet_page(base_query, args, effective_limit, actor) do
    base_query
    |> TransactionSheetQuery.apply_sort(args.sort_by, args.sort_dir)
    |> Ash.Query.load([:account, :meta_category])
    |> Ash.Query.limit(effective_limit)
    |> Ash.Query.offset(args.offset)
    |> Ash.read(actor: actor)
  end

  defp format_query_row(txn) do
    %{
      "id" => txn.id,
      "posted_at" => Date.to_iso8601(txn.date),
      "merchant_name" => txn.merchant_name,
      "amount" => TransactionSheetQuery.cents_to_decimal_string(txn.amount),
      "is_pending" => txn.is_pending,
      "account_id" => txn.account_id,
      "account_name" => txn.account && txn.account.name,
      "category_id" => txn.meta_category_id,
      "category_name" => txn.meta_category && txn.meta_category.name
    }
  end
end
