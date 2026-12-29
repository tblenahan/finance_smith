defmodule FinanceSmith.Workspace.SavedView.Changes.NormalizeAndStampParams do
  @moduledoc """
  Validates and normalizes `:params` through `ViewRegistry` and stamps
  `:schema_version` to the template's current version across `:create`,
  `:upsert_saved_view`, and `:update` while preserving partial-upsert semantics.

  On `:upsert_saved_view`, inspects any existing `{user_id, name}` row inside
  `before_action` to:
  - record `saved_view_previous_scope` in changeset context so `:household -> :personal`
    demotions broadcast revocation notifications on the household PubSub topic; and
  - eagerly persist upgraded/normalized `:params` (adding `:params` to `upsert_fields`)
    when a partial upsert hits an existing row with `schema_version < current_version`
    or switches into a registered template.
  """
  use Ash.Resource.Change

  alias FinanceSmith.Workspace.SavedView
  alias FinanceSmith.Workspace.Types.SavedViewTemplateId
  alias FinanceSmith.Workspace.ViewRegistry

  require Ash.Query

  @valid_templates SavedViewTemplateId.values()

  @impl true
  def change(changeset, _opts, context) do
    template_id = Ash.Changeset.get_attribute(changeset, :template_id)

    if template_id in @valid_templates do
      apply_for_action(changeset, changeset.action.name, template_id, context)
    else
      changeset
    end
  end

  defp apply_for_action(changeset, :create, template_id, _context) do
    raw_params = Ash.Changeset.get_attribute(changeset, :params) || %{}
    validate_and_stamp(changeset, template_id, raw_params)
  end

  defp apply_for_action(changeset, :update, template_id, _context) do
    params_changing? = Ash.Changeset.changing_attribute?(changeset, :params)
    template_changing? = Ash.Changeset.changing_attribute?(changeset, :template_id)

    if params_changing? or template_changing? do
      raw_params = effective_update_params(changeset, template_id, params_changing?)
      validate_and_stamp(changeset, template_id, raw_params)
    else
      changeset
    end
  end

  defp apply_for_action(changeset, :upsert_saved_view, template_id, context) do
    params_supplied? = get_in(changeset.context, [:saved_view_params_supplied?]) == true
    version = ViewRegistry.current_version(template_id)
    changeset = Ash.Changeset.force_change_attribute(changeset, :schema_version, version)

    changeset =
      if params_supplied? do
        raw_params = Ash.Changeset.get_attribute(changeset, :params)
        validate_and_stamp(changeset, template_id, raw_params)
      else
        seed_default_params(changeset, template_id)
      end

    inspect_existing_on_upsert(changeset, template_id, params_supplied?, context)
  end

  defp apply_for_action(changeset, _other_action, _template_id, _context), do: changeset

  defp effective_update_params(changeset, _template_id, true) do
    Ash.Changeset.get_attribute(changeset, :params)
  end

  defp effective_update_params(changeset, template_id, false) do
    data = changeset.data

    if ViewRegistry.registered?(template_id) and data.template_id == template_id do
      ViewRegistry.upcast(template_id, data.schema_version || 1, data.params || %{})
    else
      data.params || %{}
    end
  end

  defp validate_and_stamp(changeset, template_id, raw_params) do
    case ViewRegistry.validate_and_normalize(template_id, raw_params) do
      {:ok, normalized} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:params, normalized)
        |> Ash.Changeset.force_change_attribute(
          :schema_version,
          ViewRegistry.current_version(template_id)
        )

      {:error, err} ->
        Ash.Changeset.add_error(changeset, err)
    end
  end

  defp seed_default_params(changeset, template_id) do
    case ViewRegistry.validate_and_normalize(template_id, %{}) do
      {:ok, default_normalized} ->
        Ash.Changeset.force_change_attribute(changeset, :params, default_normalized)

      {:error, err} ->
        Ash.Changeset.add_error(changeset, err)
    end
  end

  defp inspect_existing_on_upsert(changeset, template_id, params_supplied?, context) do
    actor = context.actor

    Ash.Changeset.before_action(changeset, fn cs ->
      inspect_existing_row(cs, template_id, params_supplied?, actor)
    end)
  end

  defp inspect_existing_row(changeset, template_id, params_supplied?, %{id: user_id} = actor)
       when is_binary(user_id) do
    name = Ash.Changeset.get_attribute(changeset, :name)

    if is_binary(name) and name != "" do
      query = Ash.Query.filter(SavedView, user_id == ^user_id and name == ^name)

      case Ash.read_one(query, actor: actor) do
        {:ok, %SavedView{} = existing} ->
          changeset
          |> Ash.Changeset.set_context(%{saved_view_previous_scope: existing.scope})
          |> maybe_upgrade_existing_params(existing, template_id, params_supplied?)

        _other ->
          changeset
      end
    else
      changeset
    end
  end

  defp inspect_existing_row(changeset, _template_id, _params_supplied?, _actor), do: changeset

  defp maybe_upgrade_existing_params(changeset, _existing, _template_id, true), do: changeset

  defp maybe_upgrade_existing_params(changeset, existing, template_id, false) do
    if ViewRegistry.registered?(template_id) do
      candidate_params =
        if existing.template_id == template_id do
          ViewRegistry.upcast(
            template_id,
            existing.schema_version || 1,
            existing.params || %{}
          )
        else
          existing.params || %{}
        end

      case ViewRegistry.validate_and_normalize(template_id, candidate_params) do
        {:ok, normalized} ->
          maybe_persist_upgraded_params(changeset, existing, template_id, normalized)

        {:error, err} ->
          Ash.Changeset.add_error(changeset, err)
      end
    else
      changeset
    end
  end

  defp maybe_persist_upgraded_params(changeset, existing, template_id, normalized) do
    needs_upgrade? =
      existing.template_id != template_id or
        (existing.schema_version || 1) < ViewRegistry.current_version(template_id)

    if needs_upgrade? do
      upsert_fields =
        changeset.context
        |> get_in([:private, :upsert_fields])
        |> List.wrap()
        |> then(&Enum.uniq([:params | &1]))

      changeset
      |> Ash.Changeset.force_change_attribute(:params, normalized)
      |> Ash.Changeset.set_context(%{private: %{upsert_fields: upsert_fields}})
    else
      changeset
    end
  end
end
