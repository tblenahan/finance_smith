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

        accounts =
          Banking.list_accounts!(
            actor: actor,
            query: [sort: [name: :asc, id: :asc]]
          )
          |> Enum.map(fn account ->
            %{"id" => account.id, "name" => account.name}
          end)

        categories =
          Banking.list_meta_categories!(
            actor: actor,
            query: [sort: [name: :asc, id: :asc]]
          )
          |> Enum.map(fn category ->
            %{"id" => category.id, "name" => category.name}
          end)

        pinned_saved_views =
          Workspace.list_saved_views!(
            actor: actor,
            query: [filter: [pinned: true], sort: [updated_at: :desc, id: :asc]]
          )
          |> Enum.map(fn view ->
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

  policies do
    policy action(:get_workspace_context) do
      authorize_if FinanceSmith.Checks.AuthenticatedHouseholdActor
    end
  end
end
