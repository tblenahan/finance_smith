defmodule FinanceSmith.Workspace.Checks.HumanUiActor do
  @moduledoc """
  Policy check enforcing that `:commit` on `PendingChange` is only executable by
  an authenticated `FinanceSmith.Identity.User` carrying explicit
  `context: %{actor_source: :human_ui}` on the action subject.
  """

  use Ash.Policy.SimpleCheck

  alias FinanceSmith.Identity.User

  @impl true
  def describe(_opts), do: "actor is an authenticated human UI session"

  @impl true
  def match?(
        %User{id: id, household_id: hid},
        %{subject: %{context: %{actor_source: :human_ui}}},
        _opts
      )
      when is_binary(id) and byte_size(id) > 0 and is_binary(hid) and byte_size(hid) > 0 do
    true
  end

  def match?(_actor, _context, _opts), do: false
end
