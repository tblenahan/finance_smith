defmodule FinanceSmith.Banking do
  use Ash.Domain, extensions: [AshAi]

  tools do
    tool :query_transactions, FinanceSmith.Banking.Transaction, :query_transactions,
      ui: :transaction_sheet,
      description:
        "Query transactions visible to the current user (household or personal scope), returning whole-dataset Postgres totals (total_count, total_amount_sum), sparse validated filters, and up to 5 top_rows while rendering the interactive Transaction Sheet UI. SIGN CONVENTION (Plaid USD): POSITIVE amounts (+25.50) are OUTFLOWS / SPENDING (money leaving the account); NEGATIVE amounts (-100.00) are INFLOWS / INCOME / REFUNDS (money entering the account)."

    tool :fetch_transaction_sheet_rows,
         FinanceSmith.Banking.Transaction,
         :fetch_transaction_sheet_rows,
         _meta: %{"ui" => %{"visibility" => ["app"]}},
         description:
           "App-only pagination and sorting tool for the Transaction Sheet MCP App iframe (1-indexed page, page_size max 100; Plaid-signed USD amounts where positive = outflow/spend and negative = inflow/income/refund)."
  end

  mcp_resources do
    mcp_ui_resource :transaction_sheet, "ui://finance-smith/transaction-sheet.html",
      html_path: "priv/mcp_apps/transaction_sheet.html",
      title: "Transaction Sheet",
      description:
        "Read-only high-density Finance Smith transaction ledger with server-backed sorting, pagination, page quick-filter, and TSV export.",
      permissions: [clipboard_write: true],
      prefers_border: false
  end

  resources do
    resource FinanceSmith.Banking.PlaidItem do
      define :create_plaid_item_from_public_token,
        action: :create_from_public_token,
        args: [:public_token]

      define :complete_plaid_item_sync, action: :complete_sync

      define :get_plaid_item_by_id, action: :read, get_by: [:id]

      define :get_plaid_item_summary_by_id, action: :read_for_ui, get_by: [:id]

      # Returns active PlaidItems visible to the actor (own + household members').
      define :list_active_plaid_items, action: :list_active

      # Used by the dashboard to load per-plaid-item KPI aggregates.
      define :get_plaid_item_kpis, action: :read, get_by: [:id]

      # Actor-authorized real-time balance refresh. Ownership/household policy
      # applies; the access_token load is scoped inside FetchRealtimeBalances.
      define :fetch_realtime_balances, action: :fetch_realtime_balances, get_by: [:id]
    end

    resource FinanceSmith.Banking.Account do
      define :get_account_by_id, action: :read_for_ui, get_by: [:id]
      define :list_accounts, action: :read_for_ui

      # :update_cached_balances is intentionally NOT defined here. It is
      # system-only — called by BalanceRefresh and TransactionProcessor via
      # Ash.Changeset.for_update/3 directly with authorize?: false — and must
      # not be exposed as a Banking.* code interface.
    end

    resource FinanceSmith.Banking.Transaction do
      define :list_transactions, action: :list
      define :list_transaction_sheet, action: :sheet
      define :query_transactions, action: :query_transactions
      define :fetch_transaction_sheet_rows, action: :fetch_transaction_sheet_rows

      # Lightweight read for chart rendering — no pagination.
      define :list_transactions_for_chart, action: :for_chart
    end

    resource FinanceSmith.Banking.MetaCategory do
      define :list_meta_categories, action: :read
      define :get_meta_category_by_id, action: :read, get_by: [:id]
      define :update_meta_category, action: :update
      define :destroy_meta_category, action: :destroy
    end

    resource FinanceSmith.Banking.BudgetTarget do
      define :list_budget_targets, action: :read
      define :get_budget_target_by_id, action: :read, get_by: [:id]
      define :create_budget_target, action: :create
      define :update_budget_target, action: :update
      define :destroy_budget_target, action: :destroy
      define :list_budget_targets_for_window, action: :for_window
    end

    resource FinanceSmith.Banking.CategoryMapping do
      define :list_category_mappings, action: :read
      define :destroy_category_mapping, action: :destroy
    end
  end
end
