defmodule FinanceSmith.Workspace.SavedView do
  use Ash.Resource,
    domain: FinanceSmith.Workspace,
    data_layer: AshPostgres.DataLayer,
    notifiers: [Ash.Notifier.PubSub],
    authorizers: [Ash.Policy.Authorizer]

  alias FinanceSmith.Workspace.ViewRegistry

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
      change FinanceSmith.Workspace.SavedView.Changes.NormalizeAndStampParams
      change FinanceSmith.Workspace.SavedView.Changes.StampActorOwnership
    end

    create :upsert_saved_view do
      description "Idempotently create or update a named SavedView for the current actor, preserving omitted optional fields on conflict."
      accept [:name, :template_id, :params, :pinned, :scope]
      upsert? true
      upsert_identity :unique_user_saved_view_name
      change FinanceSmith.Workspace.SavedView.Changes.SetUpsertFields
      change FinanceSmith.Workspace.SavedView.Changes.NormalizeAndStampParams
      change FinanceSmith.Workspace.SavedView.Changes.StampActorOwnership
    end

    read :list do
      description "Lists SavedViews visible to the current actor with bounded pagination."

      pagination keyset?: true,
                 default_limit: 20,
                 max_page_size: 50,
                 required?: true

      prepare build(sort: [pinned: :desc, updated_at: :desc, id: :asc])
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:name, :template_id, :params, :pinned, :scope]
      change FinanceSmith.Workspace.SavedView.Changes.NormalizeAndStampParams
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

  pub_sub do
    module FinanceSmithWeb.Endpoint
    prefix "saved_view"

    publish_all :create, ["user", :user_id]
    publish_all :update, ["user", :user_id]
    publish_all :destroy, ["user", :user_id]

    publish_all :create, ["household", :household_id],
      filter: fn notification ->
        notification.data.scope == :household or
          match?(
            %{context: %{saved_view_previous_scope: :household}},
            notification.changeset
          )
      end

    publish_all :update, ["household", :household_id],
      filter: fn notification ->
        notification.data.scope == :household or
          match?(%{data: %{scope: :household}}, notification.changeset)
      end

    publish_all :destroy, ["household", :household_id],
      filter: fn notification -> notification.data.scope == :household end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      description "Unique per-user display name (1-120 chars, trimmed). Used as the lookup key when upserting."
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 120, trim?: true
    end

    attribute :template_id, FinanceSmith.Workspace.Types.SavedViewTemplateId do
      description "Dashboard view template: budget_pacing (category spend vs targets), transaction_sheet (filtered ledger), cashflow_sankey (inflow/outflow flows), spend_trend (spend over time), net_worth_accounts (balances & net worth), goals_tracker (savings/debt goals), or anomaly_inbox (unusual charges)."
      allow_nil? false
      public? true
    end

    attribute :params, :map do
      description "Template filter/configuration parameters as a plain JSON object (max nesting depth 8, max 16 KB encoded). transaction_sheet validates strictly against ViewParams.TransactionSheet."
      allow_nil? false
      default %{}
      public? true
    end

    attribute :schema_version, :integer do
      description "ViewRegistry schema version stamped when params were validated."
      allow_nil? false
      default 1
      public? true
    end

    attribute :pinned, :boolean do
      description "Whether to pin this view for quick access (defaults to false on create; preserved if omitted on upsert)."
      allow_nil? false
      default false
      public? true
    end

    attribute :scope, FinanceSmith.Workspace.Types.SavedViewScope do
      description "Visibility scope: personal (private to owner) or household (readable by household members, editable/deletable only by owner)."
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

  @doc """
  Upcasts persisted `:params` from `:schema_version` to the current template
  version and returns the typed embedded struct for registered templates (or
  the upcasted map for untyped templates).
  """
  @spec hydrate_params(t()) :: {:ok, struct() | map()} | {:error, term()}
  def hydrate_params(%{
        __struct__: __MODULE__,
        template_id: template_id,
        schema_version: schema_version,
        params: params
      }) do
    ViewRegistry.hydrate(template_id, schema_version, params)
  end

  @doc """
  Same as `hydrate_params/1`, raising an `Ash.Error` if hydration fails.
  """
  @spec hydrate_params!(t()) :: struct() | map()
  def hydrate_params!(%{__struct__: __MODULE__} = view) do
    case hydrate_params(view) do
      {:ok, hydrated} ->
        hydrated

      {:error, error} ->
        raise Ash.Error.to_error_class(error)
    end
  end
end
