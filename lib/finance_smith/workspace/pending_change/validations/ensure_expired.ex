defmodule FinanceSmith.Workspace.PendingChange.Validations.EnsureExpired do
  @moduledoc """
  Validates that a `PendingChange` has reached or passed its `:expires_at`
  timestamp before allowing transition to `:expired`.
  """

  use Ash.Resource.Validation

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_data(changeset, :expires_at) do
      %DateTime{} = expires_at ->
        if DateTime.compare(expires_at, DateTime.utc_now()) in [:lt, :eq] do
          :ok
        else
          {:error,
           field: :expires_at, message: "cannot expire a proposal before its expiration timestamp"}
        end

      _ ->
        {:error, field: :expires_at, message: "invalid expiration timestamp"}
    end
  end
end
