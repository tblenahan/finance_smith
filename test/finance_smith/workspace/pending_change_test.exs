defmodule FinanceSmith.Workspace.PendingChangeTest do
  use FinanceSmith.DataCase, async: true

  import FinanceSmith.BankingFixtures

  alias FinanceSmith.Banking
  alias FinanceSmith.Identity
  alias FinanceSmith.Workspace
  alias FinanceSmith.Workspace.PendingChange

  @password "ValidPassword1!"
  @human_ctx [context: %{actor_source: :human_ui}]

  defp unique_email, do: "pc-user-#{System.unique_integer([:positive])}@example.com"

  defp register_user! do
    Identity.register!(unique_email(), @password, authorize?: false)
  end

  defp register_household_peer!(existing_user) do
    Identity.register_and_join!(
      unique_email(),
      @password,
      existing_user.email,
      @password,
      authorize?: false
    )
  end

  defp propose_meta_category_create!(actor, overrides \\ %{}) do
    unique = System.unique_integer([:positive])

    params =
      Map.merge(
        %{
          target_resource: "FinanceSmith.Banking.MetaCategory",
          action_name: :create,
          proposed_params: %{"name" => "ProposedCat-#{unique}"},
          diff_preview: %{"after" => %{"name" => "ProposedCat-#{unique}"}},
          summary: "Create new meta category ProposedCat-#{unique}"
        },
        overrides
      )

    Workspace.propose_pending_change!(params, actor: actor)
  end

  defp force_past_expiration!(%PendingChange{id: id}, actor) do
    past = DateTime.add(DateTime.utc_now(), -3_600, :second)
    {:ok, uuid_bin} = Ecto.UUID.dump(id)

    {1, _} =
      Repo.update_all(
        from(p in "pending_changes", prefix: "core", where: p.id == ^uuid_bin),
        set: [expires_at: past]
      )

    Workspace.get_pending_change_by_id!(id, actor: actor)
  end

  describe "AshAi MCP tool exposure" do
    test "exposes propose, list, and reject tools and NEVER exposes :commit" do
      tools = AshAi.Info.tools(Workspace)
      tool_names = Enum.map(tools, & &1.name)
      tool_actions = Enum.map(tools, & &1.action)

      assert :propose_pending_change in tool_names
      assert :list_pending_changes in tool_names
      assert :reject_pending_change in tool_names

      refute :commit in tool_actions
      refute :commit_pending_change in tool_names
      assert Enum.all?(tools, &(&1.action != :commit))
    end
  end

  describe "propose action & input validation" do
    test "stamps actor ownership, defaults expires_at to ~24h, and forces :pending status" do
      user = register_user!()
      before_propose = DateTime.utc_now()

      proposal = propose_meta_category_create!(user)

      assert proposal.user_id == user.id
      assert proposal.household_id == user.household_id
      assert proposal.status == :pending

      ttl_seconds = DateTime.diff(proposal.expires_at, before_propose, :second)
      assert ttl_seconds >= 24 * 3_600 - 5
      assert ttl_seconds <= 24 * 3_600 + 60
    end

    test "accepts explicit future expires_at and rejects past expires_at" do
      user = register_user!()
      future = DateTime.add(DateTime.utc_now(), 2, :hour)
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      proposal = propose_meta_category_create!(user, %{expires_at: future})
      assert DateTime.compare(proposal.expires_at, future) == :eq

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.MetaCategory",
                   action_name: :create,
                   proposed_params: %{"name" => "PastExpiry"},
                   summary: "Past expiry test",
                   expires_at: past
                 },
                 actor: user
               )
    end

    test "validates summary constraints and plain JSON-serializable maps" do
      user = register_user!()

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.MetaCategory",
                   action_name: :create,
                   proposed_params: %{"name" => "Valid"},
                   summary: "   "
                 },
                 actor: user
               )

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.MetaCategory",
                   action_name: :create,
                   proposed_params: URI.parse("https://example.com"),
                   summary: "Struct in proposed_params"
                 },
                 actor: user
               )

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.MetaCategory",
                   action_name: :create,
                   proposed_params: %{"name" => "Valid"},
                   diff_preview: %{"bad_tuple" => {:a, :b}},
                   summary: "Tuple in diff_preview"
                 },
                 actor: user
               )
    end

    test "rejects non-allowlisted target_resource, disallowed param keys, and mismatched target_id" do
      user = register_user!()
      category = seed_meta_category!(user.household_id, "Groceries")

      for disallowed_resource <- [
            "FinanceSmith.Banking.PlaidItem",
            "FinanceSmith.Banking.Transaction",
            "FinanceSmith.Banking.Account",
            "FinanceSmith.Identity.User"
          ] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Workspace.propose_pending_change(
                   %{
                     target_resource: disallowed_resource,
                     action_name: :create,
                     proposed_params: %{},
                     summary: "Attempt unallowlisted resource"
                   },
                   actor: user
                 )
      end

      # target_id must be nil on :create
      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.MetaCategory",
                   target_id: category.id,
                   action_name: :create,
                   proposed_params: %{"name" => "ShouldFail"},
                   summary: "Create with target_id"
                 },
                 actor: user
               )

      # target_id is required on :update and :destroy
      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.MetaCategory",
                   target_id: nil,
                   action_name: :update,
                   proposed_params: %{"name" => "Renamed"},
                   summary: "Update without target_id"
                 },
                 actor: user
               )

      # Disallowed parameter key on MetaCategory (:household_id tampering)
      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.MetaCategory",
                   action_name: :create,
                   proposed_params: %{"name" => "Tampered", "household_id" => user.household_id},
                   summary: "Attempt household_id injection"
                 },
                 actor: user
               )

      # Disallowed parameter key on BudgetTarget :update (:meta_category_id not updatable)
      target = create_budget_target!(user, category)

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.BudgetTarget",
                   target_id: target.id,
                   action_name: :update,
                   proposed_params: %{"amount" => 25_000, "meta_category_id" => category.id},
                   summary: "Attempt meta_category_id update"
                 },
                 actor: user
               )

      # Disallowed parameter key on :destroy (no keys permitted)
      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.BudgetTarget",
                   target_id: target.id,
                   action_name: :destroy,
                   proposed_params: %{"amount" => 0},
                   summary: "Destroy with unexpected params"
                 },
                 actor: user
               )
    end
  end

  describe "household policy scoping" do
    test "household peers can read, reject, and commit (with human_ui context); cross-household actors are isolated" do
      owner = register_user!()
      peer = register_household_peer!(owner)
      outsider = register_user!()

      proposal_to_reject = propose_meta_category_create!(owner)

      proposal_to_commit =
        propose_meta_category_create!(owner, %{proposed_params: %{"name" => "PeerApproved"}})

      # Same-household peer sees both proposals
      peer_visible_ids =
        Workspace.list_pending_changes!(actor: peer)
        |> Enum.map(& &1.id)
        |> MapSet.new()

      assert MapSet.member?(peer_visible_ids, proposal_to_reject.id)
      assert MapSet.member?(peer_visible_ids, proposal_to_commit.id)

      # Cross-household outsider sees zero proposals
      assert Workspace.list_pending_changes!(actor: outsider) == []

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.get_pending_change_by_id(proposal_to_reject.id, actor: outsider)

      # Cross-household outsider gets Forbidden on :reject, :expire, and :commit
      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.reject_pending_change(proposal_to_reject, actor: outsider)

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.expire_pending_change(proposal_to_reject, actor: outsider)

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.commit_pending_change(
                 proposal_to_commit,
                 [actor: outsider] ++ @human_ctx
               )

      # Household peer can reject and commit (with human_ui context)
      rejected = Workspace.reject_pending_change!(proposal_to_reject, actor: peer)
      assert rejected.status == :rejected

      committed =
        Workspace.commit_pending_change!(
          proposal_to_commit,
          [actor: peer] ++ @human_ctx
        )

      assert committed.status == :committed

      categories = Banking.list_meta_categories!(actor: owner)
      assert Enum.any?(categories, &(&1.name == "PeerApproved"))
    end

    test "nil actor is forbidden across propose, read, reject, expire, and commit" do
      user = register_user!()
      proposal = propose_meta_category_create!(user)

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.propose_pending_change(
                 %{
                   target_resource: "FinanceSmith.Banking.MetaCategory",
                   action_name: :create,
                   proposed_params: %{"name" => "Anon"},
                   summary: "Anonymous proposal"
                 },
                 actor: nil
               )

      assert Workspace.list_pending_changes!(actor: nil) == []

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.reject_pending_change(proposal, actor: nil)

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.expire_pending_change(proposal, actor: nil)

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.commit_pending_change(proposal, actor: nil)
    end
  end

  describe "strict :commit human-UI enforcement" do
    test "forbids nil actor, bare %User{}, MCP context, and non-User actors even with human_ui context" do
      user = register_user!()

      proposal =
        propose_meta_category_create!(user, %{proposed_params: %{"name" => "GuardedCat"}})

      # 1. nil actor (with human_ui context) -> Forbidden
      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.commit_pending_change(proposal, [actor: nil] ++ @human_ctx)

      # 2. Bare %User{} (no context) -> Forbidden
      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.commit_pending_change(proposal, actor: user)

      # 3. %User{} with MCP context -> Forbidden
      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.commit_pending_change(
                 proposal,
                 actor: user,
                 context: %{actor_source: :mcp}
               )

      # 4. Plain map actor (not %FinanceSmith.Identity.User{}) with human_ui context -> Forbidden
      fake_actor = %{id: user.id, household_id: user.household_id}

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.commit_pending_change(proposal, [actor: fake_actor] ++ @human_ctx)

      # Proposal remains pending and target category was NOT created
      reloaded = Workspace.get_pending_change_by_id!(proposal.id, actor: user)
      assert reloaded.status == :pending
      refute Enum.any?(Banking.list_meta_categories!(actor: user), &(&1.name == "GuardedCat"))

      # 5. Authenticated %User{} with explicit context: %{actor_source: :human_ui} succeeds
      committed = Workspace.commit_pending_change!(reloaded, [actor: user] ++ @human_ctx)
      assert committed.status == :committed
      assert Enum.any?(Banking.list_meta_categories!(actor: user), &(&1.name == "GuardedCat"))
    end
  end

  describe "status transitions" do
    test "enforces valid transitions and blocks double-commits, post-terminal transitions, and premature expiration" do
      user = register_user!()

      # 1. Cannot expire a future-expires_at pending proposal
      active_proposal = propose_meta_category_create!(user)

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.expire_pending_change(active_proposal, actor: user)

      # 2. Past-expires_at pending proposal CANNOT be committed, CAN be expired, and then CANNOT be rejected/committed
      past_proposal =
        user
        |> propose_meta_category_create!(%{proposed_params: %{"name" => "ExpiredCat"}})
        |> force_past_expiration!(user)

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.commit_pending_change(past_proposal, [actor: user] ++ @human_ctx)

      refute Enum.any?(Banking.list_meta_categories!(actor: user), &(&1.name == "ExpiredCat"))

      expired = Workspace.expire_pending_change!(past_proposal, actor: user)
      assert expired.status == :expired

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.commit_pending_change(expired, [actor: user] ++ @human_ctx)

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.reject_pending_change(expired, actor: user)

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.expire_pending_change(expired, actor: user)

      # 3. Rejected proposal cannot be committed, rejected again, or expired
      rejected =
        user
        |> propose_meta_category_create!(%{proposed_params: %{"name" => "RejectedCat"}})
        |> Workspace.reject_pending_change!(actor: user)

      assert rejected.status == :rejected

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.commit_pending_change(rejected, [actor: user] ++ @human_ctx)

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.reject_pending_change(rejected, actor: user)

      # 4. Committed proposal cannot be committed again, rejected, or expired
      committed =
        user
        |> propose_meta_category_create!(%{proposed_params: %{"name" => "CommittedOnce"}})
        |> Workspace.commit_pending_change!([actor: user] ++ @human_ctx)

      assert committed.status == :committed

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.commit_pending_change(committed, [actor: user] ++ @human_ctx)

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.reject_pending_change(committed, actor: user)

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.expire_pending_change(committed, actor: user)
    end
  end

  describe "live dispatch execution & cross-household tampering protection" do
    test "executes MetaCategory :create, :update, and :destroy end-to-end" do
      user = register_user!()

      # :create
      create_prop =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.MetaCategory",
            action_name: :create,
            proposed_params: %{"name" => "Travel Fund"},
            diff_preview: %{"after" => %{"name" => "Travel Fund"}},
            summary: "Create Travel Fund category"
          },
          actor: user
        )

      committed_create =
        Workspace.commit_pending_change!(create_prop, [actor: user] ++ @human_ctx)

      assert committed_create.status == :committed

      [created_cat] =
        user
        |> then(&Banking.list_meta_categories!(actor: &1))
        |> Enum.filter(&(&1.name == "Travel Fund"))

      assert created_cat.household_id == user.household_id

      # :update (reload proposal from DB first to exercise jsonb string-key deserialization)
      update_prop =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.MetaCategory",
            target_id: created_cat.id,
            action_name: :update,
            proposed_params: %{name: "International Travel"},
            diff_preview: %{
              before: %{name: "Travel Fund"},
              after: %{name: "International Travel"}
            },
            summary: "Rename Travel Fund to International Travel"
          },
          actor: user
        )
        |> then(&Workspace.get_pending_change_by_id!(&1.id, actor: user))

      committed_update =
        Workspace.commit_pending_change!(update_prop, [actor: user] ++ @human_ctx)

      assert committed_update.status == :committed

      assert Banking.get_meta_category_by_id!(created_cat.id, actor: user).name ==
               "International Travel"

      # :destroy
      destroy_prop =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.MetaCategory",
            target_id: created_cat.id,
            action_name: :destroy,
            proposed_params: %{},
            diff_preview: %{"before" => %{"name" => "International Travel"}},
            summary: "Delete International Travel category"
          },
          actor: user
        )

      committed_destroy =
        Workspace.commit_pending_change!(destroy_prop, [actor: user] ++ @human_ctx)

      assert committed_destroy.status == :committed

      assert {:error, %Ash.Error.Invalid{}} =
               Banking.get_meta_category_by_id(created_cat.id, actor: user)
    end

    test "executes BudgetTarget :create, :update, and :destroy end-to-end" do
      user = register_user!()
      category = seed_meta_category!(user.household_id, "Dining")

      # :create (reload from DB to verify string-key + enum-string casting on commit)
      create_prop =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.BudgetTarget",
            action_name: :create,
            proposed_params: %{
              amount: 45_000,
              period_type: :monthly,
              meta_category_id: category.id
            },
            diff_preview: %{after: %{amount: 45_000, period_type: :monthly}},
            summary: "Set $450/mo dining budget"
          },
          actor: user
        )
        |> then(&Workspace.get_pending_change_by_id!(&1.id, actor: user))

      assert Workspace.commit_pending_change!(create_prop, [actor: user] ++ @human_ctx).status ==
               :committed

      [target] = Banking.list_budget_targets!(actor: user)
      assert target.amount == 45_000
      assert target.period_type == :monthly
      assert target.meta_category_id == category.id
      assert target.household_id == user.household_id

      # :update
      update_prop =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.BudgetTarget",
            target_id: target.id,
            action_name: :update,
            proposed_params: %{"amount" => 120_000, "period_type" => "quarterly"},
            diff_preview: %{"before" => %{"amount" => 45_000}, "after" => %{"amount" => 120_000}},
            summary: "Switch dining budget to $1,200 quarterly"
          },
          actor: user
        )

      assert Workspace.commit_pending_change!(update_prop, [actor: user] ++ @human_ctx).status ==
               :committed

      updated_target = Banking.get_budget_target_by_id!(target.id, actor: user)
      assert updated_target.amount == 120_000
      assert updated_target.period_type == :quarterly

      # :destroy
      destroy_prop =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.BudgetTarget",
            target_id: target.id,
            action_name: :destroy,
            summary: "Remove dining budget target"
          },
          actor: user
        )

      assert Workspace.commit_pending_change!(destroy_prop, [actor: user] ++ @human_ctx).status ==
               :committed

      assert Banking.list_budget_targets!(actor: user) == []
    end

    test "blocks cross-household target_id and meta_category_id tampering at commit time and rolls back status" do
      attacker = register_user!()
      victim = register_user!()

      victim_category = seed_meta_category!(victim.household_id, "VictimCategory")
      original_victim_name = victim_category.name
      victim_target = create_budget_target!(victim, victim_category, %{amount: 80_000})

      # 1. Attacker proposes updating victim's MetaCategory by UUID
      tampered_update =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.MetaCategory",
            target_id: victim_category.id,
            action_name: :update,
            proposed_params: %{"name" => "Hijacked"},
            summary: "Attempt cross-household rename"
          },
          actor: attacker
        )

      assert {:error, _} =
               Workspace.commit_pending_change(tampered_update, [actor: attacker] ++ @human_ctx)

      assert Workspace.get_pending_change_by_id!(tampered_update.id, actor: attacker).status ==
               :pending

      assert Banking.get_meta_category_by_id!(victim_category.id, actor: victim).name ==
               original_victim_name

      # 2. Attacker proposes destroying victim's BudgetTarget by UUID
      tampered_destroy =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.BudgetTarget",
            target_id: victim_target.id,
            action_name: :destroy,
            summary: "Attempt cross-household target deletion"
          },
          actor: attacker
        )

      assert {:error, _} =
               Workspace.commit_pending_change(tampered_destroy, [actor: attacker] ++ @human_ctx)

      assert Workspace.get_pending_change_by_id!(tampered_destroy.id, actor: attacker).status ==
               :pending

      assert Banking.get_budget_target_by_id!(victim_target.id, actor: victim).amount == 80_000

      # 3. Attacker proposes creating BudgetTarget referencing victim's meta_category_id
      tampered_create =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.BudgetTarget",
            action_name: :create,
            proposed_params: %{
              "amount" => 10_000,
              "period_type" => "quarterly",
              "meta_category_id" => victim_category.id
            },
            summary: "Attempt cross-household category link"
          },
          actor: attacker
        )

      assert {:error, %Ash.Error.Forbidden{}} =
               Workspace.commit_pending_change(tampered_create, [actor: attacker] ++ @human_ctx)

      assert Workspace.get_pending_change_by_id!(tampered_create.id, actor: attacker).status ==
               :pending

      assert Banking.list_budget_targets!(actor: attacker) == []
    end

    test "rolls back PendingChange commit when target resource validation fails" do
      user = register_user!()
      category = seed_meta_category!(user.household_id, "Utilities")

      invalid_target_prop =
        Workspace.propose_pending_change!(
          %{
            target_resource: "FinanceSmith.Banking.BudgetTarget",
            action_name: :create,
            proposed_params: %{
              "amount" => -500,
              "period_type" => "monthly",
              "meta_category_id" => category.id
            },
            summary: "Negative budget target"
          },
          actor: user
        )

      assert {:error, %Ash.Error.Invalid{}} =
               Workspace.commit_pending_change(invalid_target_prop, [actor: user] ++ @human_ctx)

      assert Workspace.get_pending_change_by_id!(invalid_target_prop.id, actor: user).status ==
               :pending

      assert Banking.list_budget_targets!(actor: user) == []
    end
  end
end
