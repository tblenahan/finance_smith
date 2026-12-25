defmodule FinanceSmith.Workspace.Types.PendingChangeStatus do
  use Ash.Type.Enum, values: [:pending, :committed, :rejected, :expired]
end
