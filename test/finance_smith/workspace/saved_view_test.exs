defmodule FinanceSmith.Workspace.SavedViewTest do
  use FinanceSmith.DataCase, async: true

  alias FinanceSmith.Identity
  alias FinanceSmith.Identity.User
  alias FinanceSmith.Workspace
  alias FinanceSmith.Workspace.SavedView

  defp unique_email, do: "saved-view-#{System.unique_integer([:positive])}@example.com"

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

  describe "create_saved_view and ownership stamping" do
    test "creates a saved view with actor ownership stamped and expected defaults" do
      user = register_user!()

      view =
        Workspace.create_saved_view!(
          %{
            name: "  Monthly Pacing  ",
            template_id: :budget_pacing
          },
          actor: user
        )

      assert %SavedView{} = view
      assert view.name == "Monthly Pacing"
      assert view.template_id == :budget_pacing
      assert view.params == %{}
      assert view.pinned == false
      assert view.scope == :personal
      assert view.user_id == user.id
      assert view.household_id == user.household_id
    end

    test "supports all configured template_id enum values" do
      user = register_user!()

      templates = [
        :budget_pacing,
        :transaction_sheet,
        :cashflow_sankey,
        :spend_trend,
        :net_worth_accounts,
        :goals_tracker,
        :anomaly_inbox
      ]

      for template <- templates do
        view =
          Workspace.create_saved_view!(
            %{name: "View #{template}", template_id: template},
            actor: user
          )

        assert view.template_id == template
      end
    end

    test "forbids create and upsert without an actor or without household_id" do
      user = register_user!()
      attrs = %{name: "Orphan View", template_id: :spend_trend}

      assert {:error, %Ash.Error.Forbidden{}} = Workspace.create_saved_view(attrs)
      assert {:error, %Ash.Error.Forbidden{}} = Workspace.upsert_saved_view(attrs)

      homeless_actor = %User{user | household_id: nil}

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.create_saved_view(attrs, actor: homeless_actor)

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.upsert_saved_view(attrs, actor: homeless_actor)
    end

    test "enforces name length constraints and per-user unique name identity on create" do
      user = register_user!()

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.create_saved_view(
                 %{name: "   ", template_id: :budget_pacing},
                 actor: user
               )

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.create_saved_view(
                 %{name: String.duplicate("x", 121), template_id: :budget_pacing},
                 actor: user
               )

      _first =
        Workspace.create_saved_view!(
          %{name: "Q2 Cashflow", template_id: :cashflow_sankey},
          actor: user
        )

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.create_saved_view(
                 %{name: "Q2 Cashflow", template_id: :spend_trend},
                 actor: user
               )
    end
  end

  describe "read visibility policies (personal vs household)" do
    test "owner sees personal and household views; household peer sees only household views; stranger sees none" do
      owner = register_user!()
      peer = share_household!(owner, register_user!())
      stranger = register_user!()

      personal_view =
        Workspace.create_saved_view!(
          %{
            name: "Owner Secret Sheet",
            template_id: :transaction_sheet,
            scope: :personal
          },
          actor: owner
        )

      household_view =
        Workspace.create_saved_view!(
          %{
            name: "Shared Budget Pacing",
            template_id: :budget_pacing,
            scope: :household,
            pinned: true
          },
          actor: owner
        )

      peer_personal_view =
        Workspace.create_saved_view!(
          %{
            name: "Peer Private Anomalies",
            template_id: :anomaly_inbox,
            scope: :personal
          },
          actor: peer
        )

      # Owner sees own personal + shared household, not peer's personal view
      owner_ids =
        Workspace.list_saved_views!(actor: owner)
        |> Enum.map(& &1.id)
        |> MapSet.new()

      assert owner_ids == MapSet.new([personal_view.id, household_view.id])
      assert {:ok, %SavedView{}} = Workspace.get_saved_view_by_id(personal_view.id, actor: owner)
      assert {:ok, %SavedView{}} = Workspace.get_saved_view_by_id(household_view.id, actor: owner)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} =
               Workspace.get_saved_view_by_id(peer_personal_view.id, actor: owner)

      # Same-household peer sees owner's household view + peer's own personal view, NOT owner's personal view
      peer_ids =
        Workspace.list_saved_views!(actor: peer)
        |> Enum.map(& &1.id)
        |> MapSet.new()

      assert peer_ids == MapSet.new([household_view.id, peer_personal_view.id])
      assert {:ok, %SavedView{}} = Workspace.get_saved_view_by_id(household_view.id, actor: peer)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} =
               Workspace.get_saved_view_by_id(personal_view.id, actor: peer)

      # Cross-household stranger sees nothing
      assert Workspace.list_saved_views!(actor: stranger) == []

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} =
               Workspace.get_saved_view_by_id(personal_view.id, actor: stranger)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} =
               Workspace.get_saved_view_by_id(household_view.id, actor: stranger)

      # Nil actor sees nothing
      assert Workspace.list_saved_views!() == []

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} =
               Workspace.get_saved_view_by_id(household_view.id)
    end
  end

  describe "owner-only update and destroy policies" do
    test "owner can update and destroy their own saved view" do
      owner = register_user!()

      view =
        Workspace.create_saved_view!(
          %{
            name: "Net Worth Draft",
            template_id: :net_worth_accounts,
            scope: :personal,
            pinned: false
          },
          actor: owner
        )

      updated =
        Workspace.update_saved_view!(
          view,
          %{
            name: "Net Worth Live",
            scope: :household,
            pinned: true,
            params: %{"include_liabilities" => true}
          },
          actor: owner
        )

      assert updated.id == view.id
      assert updated.name == "Net Worth Live"
      assert updated.scope == :household
      assert updated.pinned == true
      assert updated.params == %{"include_liabilities" => true}

      assert :ok = Workspace.destroy_saved_view!(updated, actor: owner)
      assert Workspace.list_saved_views!(actor: owner) == []
    end

    test "forbids household peer, cross-household stranger, and nil actor from updating or destroying even household-scoped views" do
      owner = register_user!()
      peer = share_household!(owner, register_user!())
      stranger = register_user!()

      shared_view =
        Workspace.create_saved_view!(
          %{
            name: "Household Goals",
            template_id: :goals_tracker,
            scope: :household
          },
          actor: owner
        )

      # Household peer can read it, but cannot update or destroy it
      assert {:ok, %SavedView{}} = Workspace.get_saved_view_by_id(shared_view.id, actor: peer)

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.update_saved_view(shared_view, %{name: "Hijacked"}, actor: peer)

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.destroy_saved_view(shared_view, actor: peer)

      # Cross-household stranger is forbidden
      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.update_saved_view(shared_view, %{name: "Hijacked"}, actor: stranger)

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.destroy_saved_view(shared_view, actor: stranger)

      # Nil actor is forbidden
      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.update_saved_view(shared_view, %{name: "Hijacked"})

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.destroy_saved_view(shared_view)

      # Original view remains intact
      intact = Workspace.get_saved_view_by_id!(shared_view.id, actor: owner)
      assert intact.name == "Household Goals"
    end
  end

  describe "upsert_saved_view idempotency and isolation" do
    test "repeated upserts for the same (actor, name) update in-place preserving id" do
      user = register_user!()

      initial =
        Workspace.upsert_saved_view!(
          %{
            name: "Dining Trend",
            template_id: :spend_trend,
            params: %{"category" => "Dining", "months" => 3},
            pinned: false,
            scope: :personal
          },
          actor: user
        )

      updated =
        Workspace.upsert_saved_view!(
          %{
            name: "Dining Trend",
            template_id: :budget_pacing,
            params: %{"category" => "Dining", "months" => 6},
            pinned: true,
            scope: :household
          },
          actor: user
        )

      assert updated.id == initial.id
      assert updated.user_id == user.id
      assert updated.household_id == user.household_id
      assert updated.template_id == :budget_pacing
      assert updated.params == %{"category" => "Dining", "months" => 6}
      assert updated.pinned == true
      assert updated.scope == :household

      assert [%SavedView{id: only_id}] = Workspace.list_saved_views!(actor: user)
      assert only_id == initial.id
    end

    test "same name upserted by a second actor creates an independent row without clobbering the first" do
      owner = register_user!()
      peer = share_household!(owner, register_user!())
      stranger = register_user!()

      owner_view =
        Workspace.upsert_saved_view!(
          %{
            name: "Weekly Review",
            template_id: :transaction_sheet,
            params: %{"window" => "7d"},
            pinned: true,
            scope: :personal
          },
          actor: owner
        )

      peer_view =
        Workspace.upsert_saved_view!(
          %{
            name: "Weekly Review",
            template_id: :anomaly_inbox,
            params: %{"window" => "14d"},
            pinned: false,
            scope: :household
          },
          actor: peer
        )

      stranger_view =
        Workspace.upsert_saved_view!(
          %{
            name: "Weekly Review",
            template_id: :cashflow_sankey,
            params: %{"window" => "30d"},
            pinned: false,
            scope: :personal
          },
          actor: stranger
        )

      assert peer_view.id != owner_view.id
      assert stranger_view.id != owner_view.id
      assert stranger_view.id != peer_view.id

      # Reload owner's view to ensure it was not clobbered
      reloaded_owner = Workspace.get_saved_view_by_id!(owner_view.id, actor: owner)
      assert reloaded_owner.template_id == :transaction_sheet
      assert reloaded_owner.params == %{"window" => "7d"}
      assert reloaded_owner.pinned == true
      assert reloaded_owner.scope == :personal
    end
  end

  describe "JSON params validation" do
    test "accepts valid nested maps, lists, and JSON primitives up to depth 8" do
      user = register_user!()

      depth_8_map =
        Enum.reduce(8..1//-1, "leaf", fn level, acc ->
          %{"level_#{level}" => acc}
        end)

      valid_params = %{
        title: "Q2 Filter",
        limit: 250,
        ratio: 0.75,
        include_pending: true,
        cursor: nil,
        tags: ["groceries", "household", 42, false, nil, %{"nested_key" => "ok"}]
      }

      view =
        Workspace.create_saved_view!(
          %{
            name: "Rich Params View",
            template_id: :transaction_sheet,
            params: valid_params
          },
          actor: user
        )

      assert is_map(view.params)

      deep_view =
        Workspace.create_saved_view!(
          %{
            name: "Depth 8 View",
            template_id: :spend_trend,
            params: depth_8_map
          },
          actor: user
        )

      assert get_in(deep_view.params, [
               "level_1",
               "level_2",
               "level_3",
               "level_4",
               "level_5",
               "level_6",
               "level_7",
               "level_8"
             ]) == "leaf"
    end

    test "rejects tuples, structs, PIDs, functions, non-string/atom keys, depth > 8, and payloads > 16KB" do
      user = register_user!()

      depth_9_map =
        Enum.reduce(9..1//-1, "too_deep", fn level, acc ->
          %{"level_#{level}" => acc}
        end)

      depth_9_list = %{
        "items" => [[[[[[[["too_deep"]]]]]]]]
      }

      oversized_map = %{"payload" => String.duplicate("a", 16_400)}

      invalid_payloads = [
        %{"tuple" => {1, 2}},
        %{"nested_list_tuple" => [1, {:bad, :tuple}]},
        %{"struct" => ~D[2026-04-01]},
        URI.parse("https://example.com"),
        %{"pid" => self()},
        %{"fun" => fn -> :ok end},
        %{123 => "numeric_key"},
        depth_9_map,
        depth_9_list,
        oversized_map
      ]

      existing =
        Workspace.create_saved_view!(
          %{name: "Update Target", template_id: :budget_pacing},
          actor: user
        )

      for bad_params <- invalid_payloads do
        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.create_saved_view(
                   %{
                     name: "Invalid-#{System.unique_integer([:positive])}",
                     template_id: :budget_pacing,
                     params: bad_params
                   },
                   actor: user
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.upsert_saved_view(
                   %{
                     name: "InvalidUpsert-#{System.unique_integer([:positive])}",
                     template_id: :budget_pacing,
                     params: bad_params
                   },
                   actor: user
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.update_saved_view(
                   existing,
                   %{params: bad_params},
                   actor: user
                 )
      end
    end
  end

  describe "AshAi domain tool exposure" do
    test "exposes :upsert_saved_view and :list_saved_views on FinanceSmith.Workspace" do
      tools = AshAi.Info.tools(FinanceSmith.Workspace)
      by_name = Map.new(tools, &{&1.name, &1})

      assert Map.has_key?(by_name, :upsert_saved_view)
      assert by_name.upsert_saved_view.resource == SavedView
      assert by_name.upsert_saved_view.action == :upsert_saved_view
      assert is_binary(by_name.upsert_saved_view.description)

      assert Map.has_key?(by_name, :list_saved_views)
      assert by_name.list_saved_views.resource == SavedView
      assert by_name.list_saved_views.action == :read
      assert is_binary(by_name.list_saved_views.description)
    end
  end
end
