defmodule FinanceSmith.Workspace.Types.PendingChangeActionName do
  use Ash.Type.Enum, values: [:create, :update, :destroy]
end
