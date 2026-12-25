defmodule FinanceSmith.Workspace do
  use Ash.Domain, extensions: [AshAi]

  tools do
    tool :upsert_saved_view, FinanceSmith.Workspace.SavedView, :upsert_saved_view,
      description: "Idempotently create or update a named SavedView for the current user."

    tool :list_saved_views, FinanceSmith.Workspace.SavedView, :read,
      description:
        "List SavedViews visible to the current user (personal views plus household-scoped views)."
  end

  resources do
    resource FinanceSmith.Workspace.SavedView do
      define :list_saved_views, action: :read
      define :get_saved_view_by_id, action: :read, get_by: [:id]
      define :create_saved_view, action: :create
      define :upsert_saved_view, action: :upsert_saved_view
      define :update_saved_view, action: :update
      define :destroy_saved_view, action: :destroy
    end
  end
end
