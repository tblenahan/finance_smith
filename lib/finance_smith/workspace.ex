defmodule FinanceSmith.Workspace do
  use Ash.Domain, extensions: [AshAi]

  tools do
    tool :propose_pending_change, FinanceSmith.Workspace.PendingChange, :propose do
      description "Propose a governed change to an allowlisted resource for human review and approval."
    end

    tool :list_pending_changes, FinanceSmith.Workspace.PendingChange, :read do
      description "List PendingChange proposals for the current user's household."
    end

    tool :reject_pending_change, FinanceSmith.Workspace.PendingChange, :reject do
      description "Reject a pending change proposal."
    end
  end

  resources do
    resource FinanceSmith.Workspace.PendingChange do
      define :list_pending_changes, action: :read
      define :get_pending_change_by_id, action: :read, get_by: [:id]
      define :propose_pending_change, action: :propose
      define :reject_pending_change, action: :reject
      define :expire_pending_change, action: :expire
      define :commit_pending_change, action: :commit
    end
  end
end
