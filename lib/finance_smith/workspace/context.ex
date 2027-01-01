defmodule FinanceSmith.Workspace.Context do
  @moduledoc """
  Read-only workspace snapshot resource exposing compact actor-scoped UUID
  reference data and compiled `ViewRegistry` schemas for `AshAi` MCP clients.
  """
  use Ash.Resource,
    domain: FinanceSmith.Workspace,
    authorizers: [Ash.Policy.Authorizer]

  alias FinanceSmith.Banking
  alias FinanceSmith.Workspace
  alias FinanceSmith.Workspace.ViewRegistry

  actions do
    action :get_workspace_context, :map do
      description "Returns a compact snapshot of the current actor's accessible accounts ({id, name}), categories ({id, name}), pinned SavedViews ({id, name, template_id, scope}), and compiled ViewRegistry schemas so callers can resolve names to UUIDs in one turn."

      run fn _input, context ->
        actor = context.actor

        with {:ok, account_records} <-
               Banking.list_accounts(actor: actor, query: [sort: [name: :asc, id: :asc]]),
             {:ok, category_records} <-
               Banking.list_meta_categories(actor: actor, query: [sort: [name: :asc, id: :asc]]),
             {:ok, view_records} <-
               Workspace.list_saved_views(
                 actor: actor,
                 query: [filter: [pinned: true], sort: [updated_at: :desc, id: :asc]]
               ) do
          accounts = Enum.map(account_records, &%{"id" => &1.id, "name" => &1.name})
          categories = Enum.map(category_records, &%{"id" => &1.id, "name" => &1.name})

          pinned_saved_views =
            Enum.map(view_records, fn view ->
              %{
                "id" => view.id,
                "name" => view.name,
                "template_id" => Atom.to_string(view.template_id),
                "scope" => Atom.to_string(view.scope)
              }
            end)

          {:ok,
           %{
             "accounts" => accounts,
             "categories" => categories,
             "pinned_saved_views" => pinned_saved_views,
             "view_schemas" => ViewRegistry.describe_schemas()
           }}
        end
      end
    end
  end

  policies do
    policy action(:get_workspace_context) do
      authorize_if FinanceSmith.Checks.AuthenticatedHouseholdActor
    end
  end
end
