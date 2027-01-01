defmodule FinanceSmith.Workspace.SavedViewTest do
  use FinanceSmith.DataCase, async: true

  alias AshAi.Tool.{Execution, Schema}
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

      homeless_actor = struct!(user, household_id: nil)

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

    test "rejects invalid template_id and invalid scope values across create, upsert, and update" do
      user = register_user!()

      existing =
        Workspace.create_saved_view!(
          %{name: "Enum Target", template_id: :budget_pacing},
          actor: user
        )

      for bad_template <- [:unknown_template, "not_a_template"] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.create_saved_view(
                   %{name: "Bad Template Create", template_id: bad_template},
                   actor: user
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.upsert_saved_view(
                   %{name: "Bad Template Upsert", template_id: bad_template},
                   actor: user
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.update_saved_view(
                   existing,
                   %{template_id: bad_template},
                   actor: user
                 )
      end

      for bad_scope <- [:public, :global, "everyone"] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.create_saved_view(
                   %{name: "Bad Scope Create", template_id: :budget_pacing, scope: bad_scope},
                   actor: user
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.upsert_saved_view(
                   %{name: "Bad Scope Upsert", template_id: :budget_pacing, scope: bad_scope},
                   actor: user
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.update_saved_view(
                   existing,
                   %{scope: bad_scope},
                   actor: user
                 )
      end
    end

    test "prevents user_id or household_id ownership spoofing on create, upsert_saved_view, and update" do
      actor = register_user!()
      victim = register_user!()

      existing =
        Workspace.create_saved_view!(
          %{name: "Actor Owned", template_id: :budget_pacing},
          actor: actor
        )

      # Direct user_id / household_id inputs are rejected as unaccepted action inputs
      for spoof_attrs <- [
            %{user_id: victim.id},
            %{household_id: victim.household_id},
            %{user_id: victim.id, household_id: victim.household_id}
          ] do
        create_attrs =
          Map.merge(%{name: "Spoof Create", template_id: :spend_trend}, spoof_attrs)

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.create_saved_view(create_attrs, actor: actor)

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.upsert_saved_view(create_attrs, actor: actor)

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.update_saved_view(existing, spoof_attrs, actor: actor)
      end

      # Even when unknown inputs are skipped, ownership stays bound to the authenticated actor
      created =
        SavedView
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Skipped Spoof Create",
            template_id: :spend_trend,
            user_id: victim.id,
            household_id: victim.household_id
          },
          actor: actor,
          skip_unknown_inputs: :*
        )
        |> Ash.create!()

      assert created.user_id == actor.id
      assert created.household_id == actor.household_id

      upserted =
        SavedView
        |> Ash.Changeset.for_create(
          :upsert_saved_view,
          %{
            name: "Skipped Spoof Create",
            template_id: :cashflow_sankey,
            user_id: victim.id,
            household_id: victim.household_id
          },
          actor: actor,
          skip_unknown_inputs: :*
        )
        |> Ash.create!()

      assert upserted.id == created.id
      assert upserted.user_id == actor.id
      assert upserted.household_id == actor.household_id

      updated =
        created
        |> Ash.Changeset.for_update(
          :update,
          %{
            name: "Still Actor Owned",
            user_id: victim.id,
            household_id: victim.household_id
          },
          actor: actor,
          skip_unknown_inputs: :*
        )
        |> Ash.update!()

      assert updated.user_id == actor.id
      assert updated.household_id == actor.household_id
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

    test "repeat upsert omitting optional fields preserves existing pinned, scope, and params values" do
      user = register_user!()

      initial =
        Workspace.upsert_saved_view!(
          %{
            name: "Household Pacing",
            template_id: :budget_pacing,
            params: %{"months" => 3, "category" => "Groceries"},
            pinned: true,
            scope: :household
          },
          actor: user
        )

      # Repeat upsert passing only name, template_id, and params preserves pinned: true and scope: :household
      params_updated =
        Workspace.upsert_saved_view!(
          %{
            name: "Household Pacing",
            template_id: :budget_pacing,
            params: %{"months" => 6, "category" => "Groceries"}
          },
          actor: user
        )

      assert params_updated.id == initial.id
      assert params_updated.params == %{"months" => 6, "category" => "Groceries"}
      assert params_updated.pinned == true
      assert params_updated.scope == :household

      # Repeat upsert omitting params as well preserves existing params, pinned, and scope
      template_only_updated =
        Workspace.upsert_saved_view!(
          %{
            name: "Household Pacing",
            template_id: :spend_trend
          },
          actor: user
        )

      assert template_only_updated.id == initial.id
      assert template_only_updated.template_id == :spend_trend
      assert template_only_updated.params == %{"months" => 6, "category" => "Groceries"}
      assert template_only_updated.pinned == true
      assert template_only_updated.scope == :household

      # Explicitly passing default values (pinned: false, scope: :personal, params: %{}) still updates them
      explicitly_reset =
        Workspace.upsert_saved_view!(
          %{
            name: "Household Pacing",
            template_id: :spend_trend,
            params: %{},
            pinned: false,
            scope: :personal
          },
          actor: user
        )

      assert explicitly_reset.id == initial.id
      assert explicitly_reset.params == %{}
      assert explicitly_reset.pinned == false
      assert explicitly_reset.scope == :personal
    end

    test "same name upserted by a second actor creates an independent row without clobbering the first" do
      owner = register_user!()
      peer = share_household!(owner, register_user!())
      stranger = register_user!()

      owner_view =
        Workspace.upsert_saved_view!(
          %{
            name: "Weekly Review",
            template_id: :spend_trend,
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
      assert reloaded_owner.template_id == :spend_trend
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
            template_id: :spend_trend,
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

  describe "AshAi domain tool exposure, JSON Schema descriptions, and bounded pagination" do
    test "exposes exact tool sets with JSON Schema descriptions" do
      user = register_user!()
      tools = AshAi.Info.tools(FinanceSmith.Workspace)
      by_name = Map.new(tools, &{&1.name, &1})

      assert MapSet.new(Map.keys(by_name)) ==
               MapSet.new([:upsert_saved_view, :list_saved_views, :get_workspace_context])

      assert by_name.upsert_saved_view.resource == SavedView
      assert by_name.upsert_saved_view.action == :upsert_saved_view
      assert by_name.upsert_saved_view.description =~ "preserving existing optional fields"

      assert by_name.list_saved_views.resource == SavedView
      assert by_name.list_saved_views.action == :list
      assert by_name.list_saved_views.description =~ "50"

      # Unauthenticated callers do not get write or actor-scoped tools exposed
      unauthed_names =
        AshAi.exposed_tools(otp_app: :finance_smith)
        |> MapSet.new(& &1.name)

      refute MapSet.member?(unauthed_names, :upsert_saved_view)
      refute MapSet.member?(unauthed_names, :get_workspace_context)
      refute MapSet.member?(unauthed_names, :query_transactions)
      refute MapSet.member?(unauthed_names, :fetch_transaction_sheet_rows)

      exposed =
        AshAi.exposed_tools(otp_app: :finance_smith, actor: user)
        |> Map.new(&{&1.name, &1})

      assert MapSet.new(Map.keys(exposed)) ==
               MapSet.new([
                 :upsert_saved_view,
                 :list_saved_views,
                 :get_workspace_context,
                 :query_transactions,
                 :fetch_transaction_sheet_rows
               ])

      upsert_schema = Schema.for_tool(exposed.upsert_saved_view, strict?: false)
      input_props = get_in(upsert_schema, ["properties", "input", "properties"])

      assert input_props["name"]["description"] =~ "Unique per-user display name"
      assert input_props["template_id"]["description"] =~ "budget_pacing"
      assert input_props["template_id"]["description"] =~ "anomaly_inbox"
      assert input_props["params"]["description"] =~ "16 KB"
      assert input_props["pinned"]["description"] =~ "pin"
      assert input_props["scope"]["description"] =~ "personal"
      assert input_props["scope"]["description"] =~ "household"

      list_schema = Schema.for_tool(exposed.list_saved_views, strict?: false)
      assert get_in(list_schema, ["properties", "limit", "default"]) == 20
    end

    test "bounds :list_saved_views pagination to default_limit 20 and max_page_size 50" do
      user = register_user!()

      for idx <- 1..55 do
        Workspace.create_saved_view!(
          %{
            name: "Bounded View #{String.pad_leading(Integer.to_string(idx), 2, "0")}",
            template_id: :transaction_sheet,
            pinned: idx == 55
          },
          actor: user
        )
      end

      default_page = Workspace.list_saved_views_paginated!(actor: user)
      assert %Ash.Page.Keyset{results: default_results, more?: true} = default_page
      assert length(default_results) == 20
      assert hd(default_results).pinned == true

      clamped_page = Workspace.list_saved_views_paginated!(actor: user, page: [limit: 500])
      assert %Ash.Page.Keyset{results: clamped_results, more?: true} = clamped_page
      assert length(clamped_results) == 50

      exposed_list_tool =
        AshAi.exposed_tools(otp_app: :finance_smith, actor: user)
        |> Enum.find(&(&1.name == :list_saved_views))

      assert {:ok, decoded, _raw} =
               Execution.run(
                 exposed_list_tool,
                 %{"limit" => 500},
                 %{actor: user},
                 encode?: false
               )

      assert decoded["limit"] == 50
      assert decoded["has_more"] == true
      assert length(decoded["results"]) == 50
    end
  end

  describe "schema_version stamping, typed :transaction_sheet validation, and hydration" do
    test "stamps schema_version: 1 across create, upsert, and update and rejects version spoofing" do
      user = register_user!()

      created =
        Workspace.create_saved_view!(
          %{name: "Stamped View", template_id: :transaction_sheet},
          actor: user
        )

      assert created.schema_version == 1

      upserted =
        Workspace.upsert_saved_view!(
          %{
            name: "Stamped View",
            template_id: :transaction_sheet,
            params: %{"merchant_query" => "Coffee"}
          },
          actor: user
        )

      assert upserted.schema_version == 1
      assert upserted.params["merchant_query"] == "Coffee"
      assert upserted.params["sort_by"] == "posted_at"
      assert upserted.params["sort_dir"] == "desc"

      updated =
        Workspace.update_saved_view!(
          upserted,
          %{params: %{"sort_by" => "amount", "sort_dir" => "asc"}},
          actor: user
        )

      assert updated.schema_version == 1
      assert updated.params["sort_by"] == "amount"

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.create_saved_view(
                 %{name: "Spoof Version", template_id: :transaction_sheet, schema_version: 99},
                 actor: user
               )
    end

    test "rejects invalid or unknown :transaction_sheet params across create, upsert, and update" do
      user = register_user!()

      existing =
        Workspace.create_saved_view!(
          %{name: "Strict Target", template_id: :transaction_sheet},
          actor: user
        )

      invalid_params = [
        %{"window" => "7d"},
        %{"start_date" => "2026-06-10", "end_date" => "2026-06-01"},
        %{"min_amount" => "50.00", "max_amount" => "10.00"},
        %{"min_amount" => "1.234"},
        %{"sort_by" => "nonexistent"}
      ]

      for bad <- invalid_params do
        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.create_saved_view(
                   %{
                     name: "Bad-#{System.unique_integer([:positive])}",
                     template_id: :transaction_sheet,
                     params: bad
                   },
                   actor: user
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.upsert_saved_view(
                   %{
                     name: "BadUpsert-#{System.unique_integer([:positive])}",
                     template_id: :transaction_sheet,
                     params: bad
                   },
                   actor: user
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.update_saved_view(existing, %{params: bad}, actor: user)
      end
    end

    test "preserves :transaction_sheet params on partial upsert and blocks incompatible template switches" do
      user = register_user!()

      initial =
        Workspace.upsert_saved_view!(
          %{
            name: "Coffee Sheet",
            template_id: :transaction_sheet,
            params: %{"merchant_query" => "Blue Bottle", "include_pending" => false},
            pinned: true,
            scope: :household
          },
          actor: user
        )

      partial =
        Workspace.upsert_saved_view!(
          %{name: "Coffee Sheet", template_id: :transaction_sheet, pinned: false},
          actor: user
        )

      assert partial.id == initial.id
      assert partial.pinned == false
      assert partial.scope == :household
      assert partial.params["merchant_query"] == "Blue Bottle"
      assert partial.params["include_pending"] == false

      # Switching an untyped view with incompatible params to :transaction_sheet without params fails
      untyped =
        Workspace.create_saved_view!(
          %{
            name: "Budget Switch",
            template_id: :budget_pacing,
            params: %{"months" => 6}
          },
          actor: user
        )

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.upsert_saved_view(
                 %{name: "Budget Switch", template_id: :transaction_sheet},
                 actor: user
               )

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.update_saved_view(untyped, %{template_id: :transaction_sheet},
                 actor: user
               )
    end

    test "hydrate_params/1 returns typed %TransactionSheet{} and lazily upcasts schema_version 0" do
      import Ecto.Query, only: [from: 2]

      user = register_user!()

      view =
        Workspace.create_saved_view!(
          %{name: "Hydrate Me", template_id: :transaction_sheet},
          actor: user
        )

      from(sv in SavedView, where: sv.id == ^view.id)
      |> FinanceSmith.Repo.update_all(
        [
          set: [
            schema_version: 0,
            params: %{"date_from" => "2026-03-01", "search" => "Trader", "sort_by" => "date"}
          ]
        ],
        prefix: "core"
      )

      legacy = Workspace.get_saved_view_by_id!(view.id, actor: user)
      assert legacy.schema_version == 0

      assert {:ok, %FinanceSmith.Workspace.ViewParams.TransactionSheet{} = sheet} =
               SavedView.hydrate_params(legacy)

      assert sheet.start_date == ~D[2026-03-01]
      assert sheet.merchant_query == "Trader"
      assert sheet.sort_by == :posted_at
      assert sheet.sort_dir == :desc
      assert sheet.include_pending == true
    end

    test "partial upsert on a v0 :transaction_sheet row upgrades params atomically with schema_version 1" do
      import Ecto.Query, only: [from: 2]

      user = register_user!()

      view =
        Workspace.create_saved_view!(
          %{name: "Legacy Upsert", template_id: :transaction_sheet},
          actor: user
        )

      from(sv in SavedView, where: sv.id == ^view.id)
      |> FinanceSmith.Repo.update_all(
        [
          set: [
            schema_version: 0,
            params: %{
              "date_from" => "2026-04-01",
              "search" => "Blue Bottle",
              "sort_by" => "date"
            }
          ]
        ],
        prefix: "core"
      )

      upgraded =
        Workspace.upsert_saved_view!(
          %{name: "Legacy Upsert", template_id: :transaction_sheet, pinned: true},
          actor: user
        )

      assert upgraded.id == view.id
      assert upgraded.pinned == true
      assert upgraded.schema_version == 1
      assert upgraded.params["start_date"] == "2026-04-01"
      assert upgraded.params["merchant_query"] == "Blue Bottle"
      assert upgraded.params["sort_by"] == "posted_at"
      refute Map.has_key?(upgraded.params, "date_from")
      refute Map.has_key?(upgraded.params, "search")

      assert {:ok, %FinanceSmith.Workspace.ViewParams.TransactionSheet{} = sheet} =
               SavedView.hydrate_params(upgraded)

      assert sheet.start_date == ~D[2026-04-01]
      assert sheet.merchant_query == "Blue Bottle"
      assert sheet.sort_by == :posted_at
    end

    test "cross-template switch from a v0 untyped view does not run :transaction_sheet v0 upcaster" do
      import Ecto.Query, only: [from: 2]

      user = register_user!()

      budget =
        Workspace.create_saved_view!(
          %{name: "Budget V0", template_id: :budget_pacing, params: %{"search" => "sneaky"}},
          actor: user
        )

      from(sv in SavedView, where: sv.id == ^budget.id)
      |> FinanceSmith.Repo.update_all([set: [schema_version: 0]], prefix: "core")

      legacy_budget = Workspace.get_saved_view_by_id!(budget.id, actor: user)

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.update_saved_view(legacy_budget, %{template_id: :transaction_sheet},
                 actor: user
               )

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.upsert_saved_view(
                 %{name: "Budget V0", template_id: :transaction_sheet},
                 actor: user
               )
    end
  end

  describe "PubSub broadcasts scoped by user and household" do
    test "personal views only broadcast to owner topic; household views broadcast to owner and household topics" do
      owner = register_user!()
      peer = share_household!(owner, register_user!())

      owner_topic = "saved_view:user:#{owner.id}"
      peer_topic = "saved_view:user:#{peer.id}"
      household_topic = "saved_view:household:#{owner.household_id}"

      FinanceSmithWeb.Endpoint.subscribe(owner_topic)
      FinanceSmithWeb.Endpoint.subscribe(peer_topic)
      FinanceSmithWeb.Endpoint.subscribe(household_topic)

      personal_view =
        Workspace.upsert_saved_view!(
          %{
            name: "Private Sheet",
            template_id: :transaction_sheet,
            params: %{"merchant_query" => "Secret"},
            scope: :personal
          },
          actor: owner
        )

      personal_id = personal_view.id

      assert_receive %{
        topic: ^owner_topic,
        payload: %Ash.Notifier.Notification{data: %SavedView{id: ^personal_id}}
      }

      refute_receive %{topic: ^household_topic}, 50
      refute_receive %{topic: ^peer_topic}, 50

      household_view =
        Workspace.upsert_saved_view!(
          %{
            name: "Shared Sheet",
            template_id: :transaction_sheet,
            params: %{"merchant_query" => "Groceries"},
            scope: :household
          },
          actor: owner
        )

      household_id = household_view.id

      assert_receive %{
        topic: ^owner_topic,
        payload: %Ash.Notifier.Notification{data: %SavedView{id: ^household_id}}
      }

      assert_receive %{
        topic: ^household_topic,
        payload: %Ash.Notifier.Notification{data: %SavedView{id: ^household_id}}
      }

      refute_receive %{topic: ^peer_topic}, 50
    end

    test "demoting :household to :personal broadcasts revocation on household topic for both update and upsert" do
      owner = register_user!()
      household_topic = "saved_view:household:#{owner.household_id}"

      FinanceSmithWeb.Endpoint.subscribe(household_topic)

      view_a =
        Workspace.create_saved_view!(
          %{
            name: "Revoke Via Update",
            template_id: :transaction_sheet,
            scope: :household
          },
          actor: owner
        )

      id_a = view_a.id
      assert_receive %{topic: ^household_topic, payload: %{data: %SavedView{id: ^id_a}}}

      Workspace.update_saved_view!(view_a, %{scope: :personal}, actor: owner)

      assert_receive %{
        topic: ^household_topic,
        payload: %{data: %SavedView{id: ^id_a, scope: :personal}}
      }

      # Subsequent personal -> personal update does not broadcast on household topic
      Workspace.update_saved_view!(
        Workspace.get_saved_view_by_id!(id_a, actor: owner),
        %{pinned: true},
        actor: owner
      )

      refute_receive %{topic: ^household_topic}, 50

      view_b =
        Workspace.upsert_saved_view!(
          %{
            name: "Revoke Via Upsert",
            template_id: :transaction_sheet,
            scope: :household
          },
          actor: owner
        )

      id_b = view_b.id
      assert_receive %{topic: ^household_topic, payload: %{data: %SavedView{id: ^id_b}}}

      Workspace.upsert_saved_view!(
        %{
          name: "Revoke Via Upsert",
          template_id: :transaction_sheet,
          scope: :personal
        },
        actor: owner
      )

      assert_receive %{
        topic: ^household_topic,
        payload: %{data: %SavedView{id: ^id_b, scope: :personal}}
      }

      # Subsequent personal -> personal upsert does not broadcast on household topic
      Workspace.upsert_saved_view!(
        %{
          name: "Revoke Via Upsert",
          template_id: :transaction_sheet,
          pinned: true
        },
        actor: owner
      )

      refute_receive %{topic: ^household_topic}, 50
    end
  end
end
