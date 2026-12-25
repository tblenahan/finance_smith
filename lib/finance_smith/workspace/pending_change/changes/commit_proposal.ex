defmodule FinanceSmith.Workspace.PendingChange.Changes.CommitProposal do
  @moduledoc """
  Commits a `:pending`, unexpired `PendingChange` on `:commit` by executing its
  target action through `DispatchAllowlist.execute/2` inside `before_action` under
  the committing human actor's Ash authorization policies.
  """

  use Ash.Resource.Change

  alias FinanceSmith.Workspace.PendingChange.DispatchAllowlist

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, fn inner_changeset ->
      execute_commit(inner_changeset, context.actor)
    end)
  end

  defp execute_commit(changeset, actor) do
    case check_committable(changeset.data, DateTime.utc_now()) do
      :ok ->
        case DispatchAllowlist.execute(changeset.data, actor) do
          {:ok, _result} ->
            Ash.Changeset.force_change_attribute(changeset, :status, :committed)

          {:error, error} ->
            Ash.Changeset.add_error(changeset, error)
        end

      {:error, field, message} ->
        Ash.Changeset.add_error(changeset, field: field, message: message)
    end
  end

  defp check_committable(%{status: status}, _now) when status != :pending do
    {:error, :status, "only pending proposals can be committed"}
  end

  defp check_committable(%{expires_at: %DateTime{} = expires_at}, now) do
    if DateTime.compare(expires_at, now) == :gt do
      :ok
    else
      {:error, :expires_at, "proposal has expired and cannot be committed"}
    end
  end

  defp check_committable(_data, _now) do
    {:error, :expires_at, "proposal expiration timestamp is missing"}
  end
end
