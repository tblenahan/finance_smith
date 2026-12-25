defmodule FinanceSmith.Workspace.SavedView.Changes.StampActorOwnership do
  @moduledoc """
  Stamps `:user_id` and `:household_id` from the current actor onto the changeset.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, %{actor: %{id: user_id, household_id: household_id}}) do
    changeset
    |> maybe_force(:user_id, user_id)
    |> maybe_force(:household_id, household_id)
  end

  def change(changeset, _opts, _context), do: changeset

  defp maybe_force(changeset, _attr, nil), do: changeset

  defp maybe_force(changeset, attr, value) do
    Ash.Changeset.force_change_attribute(changeset, attr, value)
  end
end
