defmodule FinanceSmith.Checks.AuthenticatedHouseholdActor do
  @moduledoc """
  Policy check requiring an actor map/struct with non-empty binary `:id` and
  `:household_id` fields so unauthenticated callers cannot invoke or see
  actor-scoped generic AshAi tools.
  """
  use Ash.Policy.SimpleCheck

  @impl true
  def describe(_opts), do: "actor is authenticated with a household"

  @impl true
  def match?(%{id: id, household_id: hid}, _context, _opts)
      when is_binary(id) and byte_size(id) > 0 and is_binary(hid) and byte_size(hid) > 0 do
    true
  end

  def match?(_actor, _context, _opts), do: false
end
