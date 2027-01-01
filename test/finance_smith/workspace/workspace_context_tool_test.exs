defmodule FinanceSmith.Workspace.WorkspaceContextToolTest do
  use FinanceSmith.DataCase, async: true

  alias AshAi.Tool.{Execution, Schema}
  alias FinanceSmith.BankingFixtures
  alias FinanceSmith.Identity
  alias FinanceSmith.Identity.User
  alias FinanceSmith.Workspace
  alias FinanceSmith.Workspace.ViewRegistry

  defp unique_email, do: "ctx-tool-#{System.unique_integer([:positive])}@example.com"

  defp register_user! do
    Identity.register!(unique_email(), "ValidPassword1!", authorize?: false)
  end

  defp share_household!(owner, peer) do
    peer
    |> Ash.Changeset.for_update(:update, %{})
    |> Ash.Changeset.force_change_attribute(:household_id, owner.household_id)
    |> Ash.update!(authorize?: false)

    Ash.get!(User, peer.id, authorize?: false)
  end

  test "exposes exact AshAi MCP tool sets with zero new write tools" do
    user = register_user!()

    banking_tools =
      AshAi.Info.tools(FinanceSmith.Banking)
      |> MapSet.new(& &1.name)

    assert banking_tools == MapSet.new([:query_transactions, :fetch_transaction_sheet_rows])

    workspace_tools =
      AshAi.Info.tools(FinanceSmith.Workspace)
      |> MapSet.new(& &1.name)

    assert workspace_tools ==
             MapSet.new([:upsert_saved_view, :list_saved_views, :get_workspace_context])

    unauthed_exposed =
      AshAi.exposed_tools(otp_app: :finance_smith)
      |> MapSet.new(& &1.name)

    refute MapSet.member?(unauthed_exposed, :upsert_saved_view)
    refute MapSet.member?(unauthed_exposed, :get_workspace_context)
    refute MapSet.member?(unauthed_exposed, :query_transactions)
    refute MapSet.member?(unauthed_exposed, :fetch_transaction_sheet_rows)

    authed_exposed =
      AshAi.exposed_tools(otp_app: :finance_smith, actor: user)
      |> Map.new(&{&1.name, &1})

    assert MapSet.new(Map.keys(authed_exposed)) ==
             MapSet.new([
               :upsert_saved_view,
               :list_saved_views,
               :get_workspace_context,
               :query_transactions,
               :fetch_transaction_sheet_rows
             ])

    # Confirm AshAi JSON Schema builds cleanly for read-only and app-only tools
    assert is_map(Schema.for_tool(authed_exposed.query_transactions, strict?: false))
    assert is_map(Schema.for_tool(authed_exposed.fetch_transaction_sheet_rows, strict?: false))
    assert is_map(Schema.for_tool(authed_exposed.get_workspace_context, strict?: false))
  end

  test "get_workspace_context strictly isolates accounts, categories, and pinned views by actor/household" do
    owner = register_user!()
    peer = share_household!(owner, register_user!())
    stranger = register_user!()

    owner_item = BankingFixtures.create_plaid_item!(owner)
    owner_acc = BankingFixtures.create_account!(owner_item, %{name: "Owner Checking"})

    _dup_acc =
      BankingFixtures.create_account!(owner_item, %{name: "Owner Duplicate"})
      |> Ash.Changeset.for_update(:update, %{})
      |> Ash.Changeset.force_change_attribute(:duplicate_of_id, owner_acc.id)
      |> Ash.update!(authorize?: false)

    peer_item = BankingFixtures.create_plaid_item!(peer)
    peer_acc = BankingFixtures.create_account!(peer_item, %{name: "Peer Savings"})

    stranger_item = BankingFixtures.create_plaid_item!(stranger)
    _stranger_acc = BankingFixtures.create_account!(stranger_item, %{name: "Stranger Secret"})

    owner_cat = BankingFixtures.seed_meta_category!(owner.household_id, "Dining")
    _stranger_cat = BankingFixtures.seed_meta_category!(stranger.household_id, "TopSecret")

    own_pinned =
      Workspace.create_saved_view!(
        %{
          name: "My Pinned Sheet",
          template_id: :transaction_sheet,
          pinned: true,
          scope: :personal
        },
        actor: owner
      )

    _own_unpinned =
      Workspace.create_saved_view!(
        %{
          name: "Unpinned Sheet",
          template_id: :transaction_sheet,
          pinned: false,
          scope: :personal
        },
        actor: owner
      )

    peer_shared_pinned =
      Workspace.create_saved_view!(
        %{
          name: "Shared Pinned",
          template_id: :budget_pacing,
          pinned: true,
          scope: :household
        },
        actor: peer
      )

    _peer_private_pinned =
      Workspace.create_saved_view!(
        %{
          name: "Peer Private Pinned",
          template_id: :transaction_sheet,
          pinned: true,
          scope: :personal
        },
        actor: peer
      )

    _stranger_pinned =
      Workspace.create_saved_view!(
        %{
          name: "Stranger Pinned",
          template_id: :transaction_sheet,
          pinned: true,
          scope: :household
        },
        actor: stranger
      )

    tool =
      AshAi.exposed_tools(otp_app: :finance_smith, actor: owner)
      |> Enum.find(&(&1.name == :get_workspace_context))

    assert {:ok, ctx, _raw} = Execution.run(tool, %{}, %{actor: owner}, encode?: false)

    assert MapSet.new(ctx["accounts"]) ==
             MapSet.new([
               %{"id" => owner_acc.id, "name" => "Owner Checking"},
               %{"id" => peer_acc.id, "name" => "Peer Savings"}
             ])

    assert ctx["categories"] == [%{"id" => owner_cat.id, "name" => owner_cat.name}]

    assert MapSet.new(ctx["pinned_saved_views"], & &1["id"]) ==
             MapSet.new([own_pinned.id, peer_shared_pinned.id])

    assert ctx["view_schemas"] == ViewRegistry.describe_schemas()
  end
end
