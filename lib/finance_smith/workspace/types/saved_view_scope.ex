defmodule FinanceSmith.Workspace.Types.SavedViewScope do
  use Ash.Type.Enum, values: [:household, :personal]
end
