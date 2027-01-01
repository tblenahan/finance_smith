defmodule FinanceSmith.Workspace do
  use Ash.Domain, extensions: [AshAi]

  tools do
    tool :upsert_saved_view, FinanceSmith.Workspace.SavedView, :upsert_saved_view,
      description:
        "Idempotently create or update a saved view by name for the current user, preserving existing optional fields (params, pinned, scope) when omitted."

    tool :list_saved_views, FinanceSmith.Workspace.SavedView, :list,
      description:
        "List SavedViews visible to the current user (personal views plus household-scoped views), bounded to at most 50 records per page (default 20)."

    tool :get_workspace_context, FinanceSmith.Workspace.Context, :get_workspace_context,
      description:
        "Return a compact snapshot of the current user's accessible accounts ({id, name}), categories ({id, name}), pinned SavedViews ({id, name, template_id, scope}), and compiled ViewRegistry schemas so names resolve to UUIDs in one turn."
  end

  resources do
    resource FinanceSmith.Workspace.SavedView do
      define :list_saved_views, action: :read
      define :list_saved_views_paginated, action: :list
      define :get_saved_view_by_id, action: :read, get_by: [:id]
      define :create_saved_view, action: :create
      define :upsert_saved_view, action: :upsert_saved_view
      define :update_saved_view, action: :update
      define :destroy_saved_view, action: :destroy
    end

    resource FinanceSmith.Workspace.Context do
      define :get_workspace_context, action: :get_workspace_context
    end
  end
end
