defmodule FinanceSmith.Workspace.PendingChange do
  use Ash.Resource,
    domain: FinanceSmith.Workspace,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "pending_changes"
    repo FinanceSmith.Repo
    schema "core"

    references do
      reference :household, on_delete: :delete, index?: true
      reference :user, on_delete: :delete, index?: true
    end
  end

  actions do
    defaults [:read]

    create :propose do
      primary? true

      accept [
        :target_resource,
        :target_id,
        :action_name,
        :proposed_params,
        :diff_preview,
        :summary,
        :expires_at
      ]

      allow_nil_input [:expires_at]
      change FinanceSmith.Workspace.PendingChange.Changes.PrepareProposal
    end

    update :reject do
      require_atomic? false
      accept []
      validate attribute_equals(:status, :pending)
      change set_attribute(:status, :rejected)
    end

    update :expire do
      require_atomic? false
      accept []
      validate attribute_equals(:status, :pending)

      validate FinanceSmith.Workspace.PendingChange.Validations.EnsureExpired,
        before_action?: true

      change set_attribute(:status, :expired)
    end

    update :commit do
      require_atomic? false
      accept []
      change FinanceSmith.Workspace.PendingChange.Changes.CommitProposal
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if expr(
                     not is_nil(^actor(:household_id)) and household_id == ^actor(:household_id)
                   )
    end

    policy action(:propose) do
      authorize_if expr(not is_nil(^actor(:id)) and not is_nil(^actor(:household_id)))
    end

    policy action([:reject, :expire]) do
      authorize_if expr(
                     not is_nil(^actor(:household_id)) and household_id == ^actor(:household_id)
                   )
    end

    policy action(:commit) do
      forbid_unless FinanceSmith.Workspace.Checks.HumanUiActor

      authorize_if expr(
                     not is_nil(^actor(:household_id)) and household_id == ^actor(:household_id)
                   )
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :target_resource, :string do
      allow_nil? false
      public? true
    end

    attribute :target_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :action_name, FinanceSmith.Workspace.Types.PendingChangeActionName do
      allow_nil? false
      public? true
    end

    attribute :proposed_params, :map do
      allow_nil? false
      default %{}
      public? true
    end

    attribute :diff_preview, :map do
      allow_nil? false
      default %{}
      public? true
    end

    attribute :summary, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 500, trim?: true
    end

    attribute :status, FinanceSmith.Workspace.Types.PendingChangeStatus do
      allow_nil? false
      default :pending
      public? true
    end

    attribute :expires_at, :utc_datetime_usec do
      allow_nil? false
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
end
