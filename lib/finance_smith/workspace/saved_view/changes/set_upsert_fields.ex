defmodule FinanceSmith.Workspace.SavedView.Changes.SetUpsertFields do
  @moduledoc """
  Restricts `:upsert_saved_view` conflict updates to `:template_id`, `:updated_at`,
  and only the optional attributes (`:params`, `:pinned`, `:scope`) explicitly
  supplied by the caller so omitted fields retain their persisted values.
  """
  use Ash.Resource.Change

  @optional_upsert_fields [:params, :pinned, :scope]

  @impl true
  def change(changeset, _opts, _context) do
    provided_optional =
      Enum.filter(@optional_upsert_fields, fn field ->
        Ash.Changeset.changing_attribute?(changeset, field) and
          field not in changeset.defaults
      end)

    params_supplied? = :params in provided_optional
    upsert_fields = [:template_id, :schema_version | provided_optional] ++ [:updated_at]

    Ash.Changeset.set_context(changeset, %{
      saved_view_params_supplied?: params_supplied?,
      private: %{upsert_fields: upsert_fields}
    })
  end
end
