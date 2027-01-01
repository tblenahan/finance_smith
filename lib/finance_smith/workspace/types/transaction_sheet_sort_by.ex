defmodule FinanceSmith.Workspace.Types.TransactionSheetSortBy do
  use Ash.Type.Enum, values: [:posted_at, :amount, :merchant_name]
end
