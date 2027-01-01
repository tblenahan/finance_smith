defmodule FinanceSmith.Banking.QueryTransactionsToolTest do
  use FinanceSmith.DataCase, async: true

  alias AshAi.Tool.{Execution, Schema}
  alias FinanceSmith.Banking
  alias FinanceSmith.Banking.TransactionSheetQuery
  alias FinanceSmith.BankingFixtures
  alias FinanceSmith.Identity
  alias FinanceSmith.Identity.User
  alias FinanceSmith.Workspace.ViewRegistry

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

  defp find_tool(actor, name) do
    AshAi.exposed_tools(otp_app: :finance_smith, actor: actor)
    |> Enum.find(&(&1.name == name))
  end

  test "query_transactions returns compact summary with explicit Plaid sign clarity, max 5 top_rows, sparse filters, and no bulk rows" do
    user = register_user!()
    item = BankingFixtures.create_plaid_item!(user)
    account = BankingFixtures.create_account!(item, %{name: "Everyday Checking"})

    expected_total_cents =
      Enum.reduce(1..65, 0, fn idx, acc ->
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

    assert {:ok, res} = Banking.query_transactions(%{}, actor: user)

    # Compact contract: no bulk rows, limit, or offset
    refute Map.has_key?(res, "rows")
    refute Map.has_key?(res, "limit")
    refute Map.has_key?(res, "offset")
    refute Map.has_key?(res, "filter_labels")

    assert res["total_count"] == 65
    assert res["total_amount_sum"] == expected_sum
    assert res["scope"] == "household"
    assert length(res["top_rows"]) == 5

    for row <- res["top_rows"] do
      assert MapSet.new(Map.keys(row)) == MapSet.new(["posted_at", "merchant_name", "amount"])
    end

    # Gemma sign clarity: net positive Plaid cents is labeled OUTFLOW/SPEND
    assert expected_total_cents > 0
    assert res["summary"] =~ "OUTFLOW/SPEND"
    assert res["summary"] =~ "positive = outflow/spend"
    assert res["summary"] =~ expected_sum

    # Sparse filters omit null and empty list keys so non-strict MCP schemas accept them
    assert res["filters"] == %{
             "include_pending" => true,
             "sort_by" => "posted_at",
             "sort_dir" => "desc"
           }

    # Cross-domain parity: sparse filters validate cleanly through Workspace.ViewRegistry
    assert {:ok, _canonical} =
             ViewRegistry.validate_and_normalize(:transaction_sheet, res["filters"])

    # Inflow-only summary clearly reports INFLOW/INCOME
    assert {:ok, inflow_res} =
             Banking.query_transactions(%{max_amount: Decimal.new("-1.00")}, actor: user)

    assert inflow_res["summary"] =~ "INFLOW/INCOME"
    assert inflow_res["summary"] =~ "negative = inflow/income/refund"

    # Both tool schemas build cleanly under AshAi strict?: false with zero required input args
    query_tool = find_tool(user, :query_transactions)
    fetch_tool = find_tool(user, :fetch_transaction_sheet_rows)
    query_schema = Schema.for_tool(query_tool, strict?: false)
    fetch_schema = Schema.for_tool(fetch_tool, strict?: false)

    assert get_in(query_schema, ["properties", "input", "required"]) == []
    assert get_in(fetch_schema, ["properties", "input", "required"]) == []

    for schema <- [query_schema, fetch_schema], field <- ["min_amount", "max_amount"] do
      desc = get_in(schema, ["properties", "input", "properties", field, "description"])
      assert desc =~ ~s("25.50")
      assert desc =~ ~s("-100.00")
    end

    # Explicit nil values coalesce cleanly to defaults
    assert TransactionSheetQuery.serialize_sparse_filters(%{include_pending: nil})[
             "include_pending"
           ] == true

    assert {:ok, nil_res} =
             Banking.query_transactions(
               %{
                 account_ids: nil,
                 category_ids: nil,
                 include_pending: nil,
                 sort_by: nil,
                 sort_dir: nil,
                 scope: nil
               },
               actor: user
             )

    assert nil_res["total_count"] == 65
    assert nil_res["scope"] == "household"

    assert {:ok, nil_fetch} =
             Banking.fetch_transaction_sheet_rows(
               %{
                 account_ids: nil,
                 category_ids: nil,
                 include_pending: nil,
                 sort_by: nil,
                 sort_dir: nil,
                 scope: nil,
                 page: nil,
                 page_size: nil
               },
               actor: user
             )

    assert nil_fetch["page"] == 1
    assert nil_fetch["page_size"] == 50
    assert nil_fetch["total_count"] == 65

    # Extreme scientific-notation and magnitude Decimals fail fast without OOM
    for bad_dec <- [
          "1e20",
          "-1e20",
          "1e1000000",
          "1e-1000000",
          "1000000000000.00",
          %Decimal{sign: 1, coef: 1, exp: 1_000_000},
          %Decimal{sign: 1, coef: 1, exp: -1_000_000}
        ] do
      assert {:error, %Ash.Error.Invalid{}} =
               Banking.query_transactions(%{min_amount: bad_dec}, actor: user)

      assert {:error, %Ash.Error.Invalid{}} =
               Banking.fetch_transaction_sheet_rows(%{max_amount: bad_dec}, actor: user)
    end

    assert {:ok, _} =
             Banking.query_transactions(
               %{
                 min_amount: Decimal.new("-999999999999.99"),
                 max_amount: Decimal.new("999999999999.99")
               },
               actor: user
             )
  end

  test "fetch_transaction_sheet_rows paginates 1-indexed pages (max 100), sorts deterministically, and matches query_transactions totals" do
    user = register_user!()
    item = BankingFixtures.create_plaid_item!(user)

    account =
      BankingFixtures.create_account!(item, %{name: "Checking"})
      |> Ash.Changeset.for_update(:update, %{mask: "4321"})
      |> Ash.update!(authorize?: false)

    groceries = BankingFixtures.seed_meta_category!(user.household_id, "Groceries")

    expected_total_cents =
      Enum.reduce(1..120, 0, fn idx, acc ->
        amount_cents = if rem(idx, 5) == 0, do: -(idx * 100), else: idx * 250 + 50
        date = Date.add(~D[2026-01-01], rem(idx, 60))

        BankingFixtures.create_transaction!(account, %{
          amount: amount_cents,
          date: date,
          merchant_name: "Merchant #{String.pad_leading(Integer.to_string(idx), 3, "0")}",
          meta_category_id: groceries.id
        })

        acc + amount_cents
      end)

    expected_sum = TransactionSheetQuery.cents_to_decimal_string(expected_total_cents)

    assert {:ok, summary_res} = Banking.query_transactions(%{}, actor: user)
    assert summary_res["total_count"] == 120
    assert summary_res["total_amount_sum"] == expected_sum

    # Default page 1 / page_size 50
    assert {:ok, page1} = Banking.fetch_transaction_sheet_rows(%{}, actor: user)
    assert length(page1["rows"]) == 50
    assert page1["page"] == 1
    assert page1["page_size"] == 50
    assert page1["total_count"] == summary_res["total_count"]
    assert page1["total_pages"] == 3
    assert page1["total_amount_sum"] == summary_res["total_amount_sum"]
    assert page1["total_amount_cents"] == expected_total_cents
    assert page1["has_prev_page"] == false
    assert page1["has_next_page"] == true

    sample_row = hd(page1["rows"])
    assert sample_row["account_name"] == "Checking"
    assert sample_row["account_mask"] == "4321"
    assert sample_row["category_name"] == groceries.name
    assert is_integer(sample_row["amount_cents"])

    # Page 3 at page_size 50 returns remaining 20 rows
    assert {:ok, page3} =
             Banking.fetch_transaction_sheet_rows(%{page: 3, page_size: 50}, actor: user)

    assert length(page3["rows"]) == 20
    assert page3["has_prev_page"] == true
    assert page3["has_next_page"] == false

    # Sort by amount descending puts largest positive Plaid outflow first
    fetch_tool = find_tool(user, :fetch_transaction_sheet_rows)

    assert {:ok, sorted_res, _raw} =
             Execution.run(
               fetch_tool,
               %{
                 "input" => %{
                   "sort_by" => "amount",
                   "sort_dir" => "desc",
                   "page" => 1,
                   "page_size" => 10
                 }
               },
               %{actor: user},
               encode?: false
             )

    amounts = Enum.map(sorted_res["rows"], & &1["amount_cents"])
    assert amounts == Enum.sort(amounts, :desc)

    # Reject page_size > 100 and page < 1
    assert {:error, %Ash.Error.Invalid{}} =
             Banking.fetch_transaction_sheet_rows(%{page_size: 101}, actor: user)

    assert {:error, %Ash.Error.Invalid{}} =
             Banking.fetch_transaction_sheet_rows(%{page: 0}, actor: user)
  end

  test "enforces actor/household isolation, personal vs household scope, and duplicate account exclusion on both tools" do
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
    assert {:ok, hh_summary} = Banking.query_transactions(%{scope: :household}, actor: owner)

    assert {:ok, hh_rows} =
             Banking.fetch_transaction_sheet_rows(%{scope: :household}, actor: owner)

    assert hh_summary["total_count"] == 2
    assert hh_summary["total_amount_sum"] == "55.00"
    assert hh_rows["total_count"] == 2
    assert hh_rows["total_amount_sum"] == "55.00"

    assert MapSet.new(hh_rows["rows"], & &1["merchant_name"]) ==
             MapSet.new(["Owner Coffee", "Peer Lunch"])

    # Personal scope: sees only owner's non-duplicate transactions
    assert {:ok, personal_summary} = Banking.query_transactions(%{scope: :personal}, actor: owner)

    assert {:ok, personal_rows} =
             Banking.fetch_transaction_sheet_rows(%{scope: :personal}, actor: owner)

    assert personal_summary["total_count"] == 1
    assert personal_summary["total_amount_sum"] == "40.00"
    assert personal_rows["total_count"] == 1
    assert personal_rows["total_amount_sum"] == "40.00"
    assert [row] = personal_rows["rows"]
    assert row["merchant_name"] == "Owner Coffee"
    assert row["amount"] == "40.00"

    # Unauthenticated callers are forbidden on both actions
    assert {:error, %Ash.Error.Forbidden{}} = Banking.query_transactions(%{})
    assert {:error, %Ash.Error.Forbidden{}} = Banking.fetch_transaction_sheet_rows(%{})
  end

  test "filters by date, accounts, categories, escaped merchant_query, include_pending, and Plaid-signed bounds with ViewRegistry parity" do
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
             Banking.fetch_transaction_sheet_rows(%{merchant_query: "100% Fresh_"}, actor: user)

    assert escaped_res["total_count"] == 1
    assert hd(escaped_res["rows"])["merchant_name"] == "100% Fresh_Market"

    filter_args = %{
      start_date: ~D[2026-03-01],
      end_date: ~D[2026-03-14],
      account_ids: [checking.id],
      category_ids: [groceries.id],
      include_pending: false,
      min_amount: Decimal.new("10.00"),
      max_amount: Decimal.new("40.00")
    }

    assert {:ok, filtered_summary} = Banking.query_transactions(filter_args, actor: user)
    assert {:ok, filtered_rows} = Banking.fetch_transaction_sheet_rows(filter_args, actor: user)

    assert filtered_summary["total_count"] == 2
    assert filtered_summary["total_amount_sum"] == "55.50"
    assert filtered_rows["total_count"] == 2
    assert filtered_rows["total_amount_sum"] == "55.50"

    # Sparse filters include all active non-null/non-empty keys and validate in ViewRegistry
    assert filtered_summary["filters"] == %{
             "start_date" => "2026-03-01",
             "end_date" => "2026-03-14",
             "account_ids" => [checking.id],
             "category_ids" => [groceries.id],
             "include_pending" => false,
             "min_amount" => "10.00",
             "max_amount" => "40.00",
             "sort_by" => "posted_at",
             "sort_dir" => "desc"
           }

    assert {:ok, _validated} =
             ViewRegistry.validate_and_normalize(:transaction_sheet, filtered_summary["filters"])

    # Invalid bounds return Invalid error
    assert {:error, %Ash.Error.Invalid{}} =
             Banking.query_transactions(
               %{start_date: ~D[2026-03-20], end_date: ~D[2026-03-01]},
               actor: user
             )

    assert {:error, %Ash.Error.Invalid{}} =
             Banking.fetch_transaction_sheet_rows(%{min_amount: Decimal.new("10.123")},
               actor: user
             )

    # Length bounds enforced on :query_transactions, :fetch_transaction_sheet_rows, and :sheet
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
               Banking.fetch_transaction_sheet_rows(bad_args, actor: user)

      assert {:error, %Ash.Error.Invalid{}} =
               Banking.list_transaction_sheet(bad_args, actor: user, page: [limit: 50, offset: 0])
    end
  end
end
