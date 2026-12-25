defmodule FinanceSmith.Workspace.SavedView do
  use Ash.Resource,
    domain: FinanceSmith.Workspace,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "saved_views"
    repo FinanceSmith.Repo
    schema "core"

    references do
      reference :household, on_delete: :delete, index?: true
      reference :user, on_delete: :delete, index?: true
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:name, :template_id, :params, :pinned, :scope]
      validate FinanceSmith.Workspace.SavedView.Validations.ValidateJsonParams
      change FinanceSmith.Workspace.SavedView.Changes.StampActorOwnership
    end

    create :upsert_saved_view do
      description "Idempotently create or update a named SavedView for the current actor."
      accept [:name, :template_id, :params, :pinned, :scope]
      upsert? true
      upsert_identity :unique_user_saved_view_name
      upsert_fields {:replace, [:template_id, :params, :pinned, :scope, :updated_at]}
      validate FinanceSmith.Workspace.SavedView.Validations.ValidateJsonParams
      change FinanceSmith.Workspace.SavedView.Changes.StampActorOwnership
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:name, :template_id, :params, :pinned, :scope]
      validate FinanceSmith.Workspace.SavedView.Validations.ValidateJsonParams
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if expr(
                     user_id == ^actor(:id) or
                       (scope == :household and not is_nil(^actor(:household_id)) and
                          household_id == ^actor(:household_id))
                   )
    end

    policy action([:create, :upsert_saved_view]) do
      authorize_if expr(not is_nil(^actor(:id)) and not is_nil(^actor(:household_id)))
    end

    policy action_type([:update, :destroy]) do
      authorize_if expr(user_id == ^actor(:id))
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 120, trim?: true
    end

    attribute :template_id, FinanceSmith.Workspace.Types.SavedViewTemplateId do
      allow_nil? false
      public? true
    end

    attribute :params, :map do
      allow_nil? false
      default %{}
      public? true
    end

    attribute :pinned, :boolean do
      allow_nil? false
      default false
      public? true
    end

    attribute :scope, FinanceSmith.Workspace.Types.SavedViewScope do
      allow_nil? false
      default :personal
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :user, FinanceSmith.Identity.User do
      allow_nil? false
      public? true
    end

    belongs_to :household, FinanceSmith.Identity.Household do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_user_saved_view_name, [:user_id, :name]
  end
end
