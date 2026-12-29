defmodule FinanceSmith.Banking.QueryTransactionsToolTest do
  use FinanceSmith.DataCase, async: true

  alias AshAi.Tool.{Execution, Schema}
  alias FinanceSmith.Banking
  alias FinanceSmith.Banking.TransactionSheetQuery
  alias FinanceSmith.BankingFixtures
  alias FinanceSmith.Identity
  alias FinanceSmith.Identity.User

  defp unique_email, do: "query-tx-#{System.unique_integer([:positive])}@example.com"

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

  defp query_tool(actor) do
    AshAi.exposed_tools(otp_app: :finance_smith, actor: actor)
    |> Enum.find(&(&1.name == :query_transactions))
  end

  test "returns whole-dataset Postgres count and Plaid-signed Decimal sum when total_count > limit and clamps limit at 100" do
    user = register_user!()
    item = BankingFixtures.create_plaid_item!(user)
    account = BankingFixtures.create_account!(item, %{name: "Everyday Checking"})

    # Create 120 rows mixing outflows (> 0 cents) and inflows (< 0 cents)
    expected_total_cents =
      Enum.reduce(1..120, 0, fn idx, acc ->
        amount_cents = if rem(idx, 5) == 0, do: -(idx * 100), else: idx * 250 + 50
        date = Date.add(~D[2026-01-01], rem(idx, 60))

        BankingFixtures.create_transaction!(account, %{
          amount: amount_cents,
          date: date,
          merchant_name: "Merchant #{idx}"
        })

        acc + amount_cents
      end)

    expected_sum = TransactionSheetQuery.cents_to_decimal_string(expected_total_cents)

    # Default limit is 25 while total_count / total_amount_sum reflect all 120 rows
    assert {:ok, default_res} = Banking.query_transactions(%{}, actor: user)
    assert length(default_res["rows"]) == 25
    assert default_res["limit"] == 25
    assert default_res["offset"] == 0
    assert default_res["has_next_page"] == true
    assert default_res["total_count"] == 120
    assert default_res["total_amount_sum"] == expected_sum

    # Requesting limit: 250 is clamped to 100; totals remain whole-dataset (120 rows)
    tool = query_tool(user)
    assert {:ok, _schema} = {:ok, Schema.for_tool(tool, strict?: false)}

    assert {:ok, clamped_res, _raw} =
             Execution.run(
               tool,
               %{"input" => %{"limit" => 250, "offset" => 0}},
               %{actor: user},
               encode?: false
             )

    assert length(clamped_res["rows"]) == 100
    assert clamped_res["limit"] == 100
    assert clamped_res["offset"] == 0
    assert clamped_res["has_next_page"] == true
    assert clamped_res["total_count"] == 120
    assert clamped_res["total_amount_sum"] == expected_sum

    # Page 2 at offset 100 returns remaining 20 rows and has_next_page == false
    assert {:ok, tail_res} =
             Banking.query_transactions(%{limit: 100, offset: 100}, actor: user)

    assert length(tail_res["rows"]) == 20
    assert tail_res["offset"] == 100
    assert tail_res["has_next_page"] == false
    assert tail_res["total_count"] == 120
    assert tail_res["total_amount_sum"] == expected_sum
  end

  test "enforces actor/household isolation, personal vs household scope, and duplicate account exclusion" do
    owner = register_user!()
    peer = share_household!(owner, register_user!())
    stranger = register_user!()

    owner_item = BankingFixtures.create_plaid_item!(owner)
    owner_acc = BankingFixtures.create_account!(owner_item, %{name: "Owner Card"})

    dup_acc =
      BankingFixtures.create_account!(owner_item, %{name: "Owner Dup Card"})
      |> Ash.Changeset.for_update(:update, %{})
      |> Ash.Changeset.force_change_attribute(:duplicate_of_id, owner_acc.id)
      |> Ash.update!(authorize?: false)

    peer_item = BankingFixtures.create_plaid_item!(peer)
    peer_acc = BankingFixtures.create_account!(peer_item, %{name: "Peer Checking"})

    stranger_item = BankingFixtures.create_plaid_item!(stranger)
    stranger_acc = BankingFixtures.create_account!(stranger_item, %{name: "Stranger Checking"})

    BankingFixtures.create_transaction!(owner_acc, %{amount: 4000, merchant_name: "Owner Coffee"})

    BankingFixtures.create_transaction!(dup_acc, %{
      amount: 99_900,
      merchant_name: "Duplicate Ghost"
    })

    BankingFixtures.create_transaction!(peer_acc, %{amount: 1500, merchant_name: "Peer Lunch"})
    BankingFixtures.create_transaction!(stranger_acc, %{amount: 77_700, merchant_name: "Secret"})

    # Household scope (default): sees owner + peer, excludes duplicate & stranger
    assert {:ok, hh_res} = Banking.query_transactions(%{scope: :household}, actor: owner)
    assert hh_res["total_count"] == 2
    assert hh_res["total_amount_sum"] == "55.00"

    assert MapSet.new(hh_res["rows"], & &1["merchant_name"]) ==
             MapSet.new(["Owner Coffee", "Peer Lunch"])

    # Personal scope: sees only owner's non-duplicate transactions
    assert {:ok, personal_res} = Banking.query_transactions(%{scope: :personal}, actor: owner)
    assert personal_res["total_count"] == 1
    assert personal_res["total_amount_sum"] == "40.00"
    assert [row] = personal_res["rows"]
    assert row["merchant_name"] == "Owner Coffee"
    assert row["amount"] == "40.00"

    # Unauthenticated caller is forbidden
    assert {:error, %Ash.Error.Forbidden{}} = Banking.query_transactions(%{})
  end

  test "filters by date, accounts, categories, escaped merchant_query, include_pending, and Plaid-signed Decimal bounds" do
    user = register_user!()
    item = BankingFixtures.create_plaid_item!(user)
    checking = BankingFixtures.create_account!(item, %{name: "Checking"})
    savings = BankingFixtures.create_account!(item, %{name: "Savings"})
    groceries = BankingFixtures.seed_meta_category!(user.household_id, "Groceries")
    income = BankingFixtures.seed_meta_category!(user.household_id, "Income")

    BankingFixtures.create_transaction!(checking, %{
      amount: 2550,
      date: ~D[2026-03-10],
      merchant_name: "100% Fresh_Market",
      is_pending: false,
      meta_category_id: groceries.id
    })

    BankingFixtures.create_transaction!(checking, %{
      amount: 3000,
      date: ~D[2026-03-11],
      merchant_name: "1000 FreshXMarket",
      is_pending: false,
      meta_category_id: groceries.id
    })

    BankingFixtures.create_transaction!(checking, %{
      amount: 5000,
      date: ~D[2026-03-12],
      merchant_name: "Pending Grocery",
      is_pending: true,
      meta_category_id: groceries.id
    })

    BankingFixtures.create_transaction!(savings, %{
      amount: -10_000,
      date: ~D[2026-03-15],
      merchant_name: "Payroll Refund",
      is_pending: false,
      meta_category_id: income.id
    })

    # LIKE wildcard escaping: literal "100% Fresh_" matches only the first row
    assert {:ok, escaped_res} =
             Banking.query_transactions(%{merchant_query: "100% Fresh_"}, actor: user)

    assert escaped_res["total_count"] == 1
    assert hd(escaped_res["rows"])["merchant_name"] == "100% Fresh_Market"

    # include_pending: false + category_ids + account_ids + date range
    assert {:ok, filtered_res} =
             Banking.query_transactions(
               %{
                 start_date: ~D[2026-03-01],
                 end_date: ~D[2026-03-14],
                 account_ids: [checking.id],
                 category_ids: [groceries.id],
                 include_pending: false
               },
               actor: user
             )

    assert filtered_res["total_count"] == 2
    assert filtered_res["total_amount_sum"] == "55.50"

    # Plaid-signed inflow bounds (-150.00 to -50.00 captures -100.00 inflow)
    assert {:ok, inflow_res} =
             Banking.query_transactions(
               %{min_amount: Decimal.new("-150.00"), max_amount: Decimal.new("-50.00")},
               actor: user
             )

    assert inflow_res["total_count"] == 1
    assert inflow_res["total_amount_sum"] == "-100.00"
    assert hd(inflow_res["rows"])["amount"] == "-100.00"

    # Invalid bounds return Invalid error
    assert {:error, %Ash.Error.Invalid{}} =
             Banking.query_transactions(
               %{start_date: ~D[2026-03-20], end_date: ~D[2026-03-01]},
               actor: user
             )

    assert {:error, %Ash.Error.Invalid{}} =
             Banking.query_transactions(%{min_amount: Decimal.new("10.123")}, actor: user)

    # Length bounds enforced on both :query_transactions and :sheet
    too_long_query = String.duplicate("x", 201)
    too_many_uuids = for _ <- 1..101, do: Ash.UUID.generate()

    for bad_args <- [
          %{merchant_query: too_long_query},
          %{account_ids: too_many_uuids},
          %{category_ids: too_many_uuids}
        ] do
      assert {:error, %Ash.Error.Invalid{}} =
               Banking.query_transactions(bad_args, actor: user)

      assert {:error, %Ash.Error.Invalid{}} =
               Banking.list_transaction_sheet(bad_args, actor: user, page: [limit: 50, offset: 0])
    end
  end
end
