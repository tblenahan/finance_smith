defmodule FinanceSmith.Workspace.ViewRegistryTest do
  use ExUnit.Case, async: true

  alias FinanceSmith.Workspace.ViewParams.TransactionSheet
  alias FinanceSmith.Workspace.ViewRegistry

  describe "registered?/1 and current_version/1" do
    test "registers :transaction_sheet at v1 and keeps the other 6 templates unregistered" do
      assert ViewRegistry.registered?(:transaction_sheet)
      assert ViewRegistry.current_version(:transaction_sheet) == 1

      for untyped <- [
            :budget_pacing,
            :cashflow_sankey,
            :spend_trend,
            :net_worth_accounts,
            :goals_tracker,
            :anomaly_inbox
          ] do
        refute ViewRegistry.registered?(untyped)
        assert ViewRegistry.current_version(untyped) == 1
      end
    end
  end

  describe "validate_and_normalize/2" do
    test "casts and normalizes valid :transaction_sheet params into a canonical string-keyed map" do
      acc_id = Ash.UUID.generate()
      cat_id = Ash.UUID.generate()

      raw = %{
        start_date: "2026-01-01",
        end_date: "2026-01-31",
        account_ids: [acc_id],
        category_ids: [cat_id],
        merchant_query: "  Coffee Shop  ",
        include_pending: false,
        min_amount: "12.50",
        max_amount: "99.99",
        sort_by: "amount",
        sort_dir: "asc"
      }

      assert {:ok, normalized} = ViewRegistry.validate_and_normalize(:transaction_sheet, raw)

      assert normalized == %{
               "start_date" => "2026-01-01",
               "end_date" => "2026-01-31",
               "account_ids" => [acc_id],
               "category_ids" => [cat_id],
               "merchant_query" => "Coffee Shop",
               "include_pending" => false,
               "min_amount" => "12.50",
               "max_amount" => "99.99",
               "sort_by" => "amount",
               "sort_dir" => "asc"
             }
    end

    test "applies embedded defaults and normalizes blank merchant_query to nil" do
      assert {:ok, normalized} =
               ViewRegistry.validate_and_normalize(:transaction_sheet, %{
                 "merchant_query" => "   "
               })

      assert normalized == %{
               "start_date" => nil,
               "end_date" => nil,
               "account_ids" => [],
               "category_ids" => [],
               "merchant_query" => nil,
               "include_pending" => true,
               "min_amount" => nil,
               "max_amount" => nil,
               "sort_by" => "posted_at",
               "sort_dir" => "desc"
             }
    end

    test "rejects unknown keys, duplicate atom/string keys, invalid ranges, >2 decimal places, and length overflows" do
      too_many_uuids = for _ <- 1..101, do: Ash.UUID.generate()

      invalid_cases = [
        %{"window" => "7d"},
        %{:sort_by => "asc", "sort_by" => "desc"},
        %{"start_date" => "2026-05-10", "end_date" => "2026-05-01"},
        %{"min_amount" => "50.00", "max_amount" => "10.00"},
        %{"min_amount" => "10.123"},
        %{"min_amount" => "1e20"},
        %{"min_amount" => "-1e20"},
        %{"min_amount" => "1e1000000"},
        %{"min_amount" => "1e-1000000"},
        %{"max_amount" => "1000000000000.00"},
        %{"max_amount" => "NaN"},
        %{"sort_by" => "invalid_col"},
        %{"sort_dir" => "sideways"},
        %{"account_ids" => ["not-a-uuid"]},
        %{"merchant_query" => String.duplicate("a", 201)},
        %{"account_ids" => too_many_uuids},
        %{"category_ids" => too_many_uuids}
      ]

      for payload <- invalid_cases do
        assert {:error, error_opts} =
                 ViewRegistry.validate_and_normalize(:transaction_sheet, payload)

        assert Keyword.get(error_opts, :field) == :params
      end

      assert {:ok, %{"min_amount" => "-999999999999.99", "max_amount" => "999999999999.99"}} =
               ViewRegistry.validate_and_normalize(:transaction_sheet, %{
                 "min_amount" => "-999999999999.99",
                 "max_amount" => "999999999999.99"
               })
    end

    test "falls back to generic JSON validation for unimplemented templates" do
      payload = %{"window" => "30d", "buckets" => [1, 2, 3]}
      assert {:ok, ^payload} = ViewRegistry.validate_and_normalize(:spend_trend, payload)

      assert {:error, _} =
               ViewRegistry.validate_and_normalize(:budget_pacing, %{"bad" => {1, 2}})
    end
  end

  describe "upcast/3 and upcast/4" do
    test "upgrades legacy v0 :transaction_sheet keys to v1 without overwriting explicit v1 keys" do
      cat_id = Ash.UUID.generate()

      legacy = %{
        "date_from" => "2026-02-01",
        "date_to" => "2026-02-28",
        "search" => "Whole Foods",
        "category" => cat_id,
        "sort_by" => "date"
      }

      upcasted = ViewRegistry.upcast(:transaction_sheet, 0, legacy)

      assert upcasted == %{
               "start_date" => "2026-02-01",
               "end_date" => "2026-02-28",
               "merchant_query" => "Whole Foods",
               "category_ids" => [cat_id],
               "sort_by" => "posted_at"
             }

      assert {:ok, %TransactionSheet{} = struct} =
               ViewRegistry.hydrate(:transaction_sheet, 0, legacy)

      assert struct.start_date == ~D[2026-02-01]
      assert struct.end_date == ~D[2026-02-28]
      assert struct.merchant_query == "Whole Foods"
      assert struct.category_ids == [cat_id]
      assert struct.sort_by == :posted_at
      assert struct.sort_dir == :desc
    end

    test "executes sequential recursive upgrades across versions 1 -> 2 -> 3" do
      step_fun = fn
        :transaction_sheet, 1, params ->
          params
          |> Map.put("v2_migrated", true)
          |> Map.update!("steps", &(&1 ++ ["1->2"]))

        :transaction_sheet, 2, params ->
          params
          |> Map.put("v3_migrated", true)
          |> Map.update!("steps", &(&1 ++ ["2->3"]))
      end

      upgraded =
        ViewRegistry.upcast(:transaction_sheet, 1, %{"steps" => []},
          target_version: 3,
          step_fun: step_fun
        )

      assert upgraded == %{
               "steps" => ["1->2", "2->3"],
               "v2_migrated" => true,
               "v3_migrated" => true
             }

      # Already at target version: no-op
      assert ViewRegistry.upcast(:transaction_sheet, 3, %{"steps" => ["done"]},
               target_version: 3,
               step_fun: step_fun
             ) == %{"steps" => ["done"]}
    end
  end

  describe "describe_schemas/0" do
    test "returns JSON-safe compiled metadata for all 7 templates" do
      schemas = ViewRegistry.describe_schemas()

      assert MapSet.new(Map.keys(schemas)) ==
               MapSet.new([
                 "budget_pacing",
                 "transaction_sheet",
                 "cashflow_sankey",
                 "spend_trend",
                 "net_worth_accounts",
                 "goals_tracker",
                 "anomaly_inbox"
               ])

      ts_schema = schemas["transaction_sheet"]
      assert ts_schema["current_version"] == 1
      assert ts_schema["typed"] == true

      field_names = MapSet.new(ts_schema["fields"], & &1["name"])

      assert field_names ==
               MapSet.new([
                 "start_date",
                 "end_date",
                 "account_ids",
                 "category_ids",
                 "merchant_query",
                 "include_pending",
                 "min_amount",
                 "max_amount",
                 "sort_by",
                 "sort_dir"
               ])

      sort_by_field = Enum.find(ts_schema["fields"], &(&1["name"] == "sort_by"))
      assert sort_by_field["type"] == "enum"
      assert sort_by_field["enum_values"] == ["posted_at", "amount", "merchant_name"]
      assert sort_by_field["default"] == "posted_at"
      assert is_binary(sort_by_field["description"])

      assert schemas["spend_trend"]["typed"] == false
      assert {:ok, _json} = Jason.encode(schemas)
    end
  end
end
