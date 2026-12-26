defmodule FinanceSmith.Workspace.Types.SavedViewTemplateId do
  use Ash.Type.Enum,
    values: [
      :budget_pacing,
      :transaction_sheet,
      :cashflow_sankey,
      :spend_trend,
      :net_worth_accounts,
      :goals_tracker,
      :anomaly_inbox
    ]
end
