defmodule FinanceSmith.Workspace.PendingChange.Changes.PrepareProposal do
  @moduledoc """
  Prepares a new `PendingChange` proposal on `:propose`:
  - Stamps `:user_id` and `:household_id` from the authenticated actor.
  - Forces `:status` to `:pending`.
  - Defaults `:expires_at` to 24 hours in the future when omitted/nil, or
    validates that an explicit `:expires_at` is strictly in the future.
  - Validates target resource, action name, target ID, `proposed_params`, and
    `diff_preview` against `DispatchAllowlist`.
  """

  use Ash.Resource.Change

  alias FinanceSmith.Workspace.PendingChange.DispatchAllowlist

  @default_ttl_hours 24

  @impl true
  def change(changeset, _opts, context) do
    now = DateTime.utc_now()
    skip_fields = errored_fields(changeset)

    changeset
    |> stamp_actor_ownership(context)
    |> Ash.Changeset.force_change_attribute(:status, :pending)
    |> ensure_future_expires_at(now, skip_fields)
    |> validate_allowlist(skip_fields)
  end

  defp stamp_actor_ownership(changeset, %{actor: %{id: user_id, household_id: household_id}})
       when is_binary(user_id) and is_binary(household_id) do
    changeset
    |> Ash.Changeset.force_change_attribute(:user_id, user_id)
    |> Ash.Changeset.force_change_attribute(:household_id, household_id)
  end

  defp stamp_actor_ownership(changeset, _context), do: changeset

  defp ensure_future_expires_at(changeset, now, skip_fields) do
    if MapSet.member?(skip_fields, :expires_at) do
      changeset
    else
      case Ash.Changeset.get_attribute(changeset, :expires_at) do
        nil ->
          Ash.Changeset.force_change_attribute(
            changeset,
            :expires_at,
            DateTime.add(now, @default_ttl_hours, :hour)
          )

        %DateTime{} = expires_at ->
          check_future_timestamp(changeset, expires_at, now)
      end
    end
  end

  defp check_future_timestamp(changeset, expires_at, now) do
    if DateTime.compare(expires_at, now) == :gt do
      changeset
    else
      Ash.Changeset.add_error(changeset, field: :expires_at, message: "must be in the future")
    end
  end

  defp validate_allowlist(changeset, skip_fields) do
    attrs = %{
      target_resource: Ash.Changeset.get_attribute(changeset, :target_resource),
      target_id: Ash.Changeset.get_attribute(changeset, :target_id),
      action_name: Ash.Changeset.get_attribute(changeset, :action_name),
      proposed_params: Ash.Changeset.get_attribute(changeset, :proposed_params),
      diff_preview: Ash.Changeset.get_attribute(changeset, :diff_preview)
    }

    attrs
    |> DispatchAllowlist.validate_proposal(skip_fields)
    |> Enum.reduce(changeset, fn {field, message}, acc ->
      Ash.Changeset.add_error(acc, field: field, message: message)
    end)
  end

  defp errored_fields(changeset) do
    changeset.errors
    |> Enum.flat_map(fn
      %{field: field} when is_atom(field) and not is_nil(field) -> [field]
      %{fields: fields} when is_list(fields) -> fields
      _ -> []
    end)
    |> MapSet.new()
  end
end
