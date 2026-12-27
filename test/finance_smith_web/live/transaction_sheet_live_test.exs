defmodule FinanceSmithWeb.TransactionSheetLiveTest do
  use FinanceSmithWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias FinanceSmith.BankingFixtures
  alias FinanceSmith.Identity
  alias FinanceSmith.Identity.User
  alias FinanceSmith.Repo
  alias FinanceSmith.Workspace
  alias FinanceSmith.Workspace.SavedView

  defp unique_email, do: "tx-sheet-lv-#{System.unique_integer([:positive])}@example.com"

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

  describe "mount and read-only rendering" do
    test "redirects unauthenticated requests to login", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/users/log_in"}}} = live(conn, "/transactions")
    end

    test "renders empty state and active Transactions nav link", %{conn: conn} do
      user = register_user!()

      {:ok, _view, html} = conn |> log_in_user(user) |> live("/transactions")

      assert html =~ "Transactions"
      assert html =~ "No matching transactions found."
      assert html =~ "0 total"
    end

    test "renders signed monetary amounts and pending badge", %{conn: conn} do
      user = register_user!()
      item = BankingFixtures.create_plaid_item!(user)
      account = BankingFixtures.create_account!(item, %{name: "Checking"})
      category = BankingFixtures.seed_meta_category!(user.household_id, "Dining")

      BankingFixtures.create_transaction!(account, %{
        amount: 2550,
        date: ~D[2026-06-10],
        merchant_name: "Blue Bottle",
        is_pending: true,
        meta_category_id: category.id
      })

      BankingFixtures.create_transaction!(account, %{
        amount: -10_000,
        date: ~D[2026-06-11],
        merchant_name: "Direct Deposit",
        is_pending: false,
        meta_category_id: category.id
      })

      {:ok, _view, html} = conn |> log_in_user(user) |> live("/transactions")

      assert html =~ "Blue Bottle"
      assert html =~ "pending"
      assert html =~ "-$25.50"
      assert html =~ "Direct Deposit"
      assert html =~ "+$100.00"
      assert html =~ "Showing 1–2 of 2"
    end
  end

  describe "offset pagination, sorting, filtering, and scope toggling" do
    test "paginates across multiple offset pages (> 50 rows)", %{conn: conn} do
      user = register_user!()
      item = BankingFixtures.create_plaid_item!(user)
      account = BankingFixtures.create_account!(item, %{name: "Main Checking"})

      for idx <- 1..65 do
        label = String.pad_leading(Integer.to_string(idx), 2, "0")

        BankingFixtures.create_transaction!(account, %{
          amount: idx * 100,
          date: Date.add(~D[2026-01-01], idx),
          merchant_name: "Vendor-#{label}"
        })
      end

      {:ok, view, html} = conn |> log_in_user(user) |> live("/transactions")

      assert html =~ "Showing 1–50 of 65"
      assert html =~ "Vendor-65"
      refute html =~ "Vendor-01"

      html_page_2 =
        view
        |> element("a", "Next →")
        |> render_click()

      assert_patch(view, "/transactions?page=2")
      assert html_page_2 =~ "Showing 51–65 of 65"
      assert html_page_2 =~ "Vendor-01"
      refute html_page_2 =~ "Vendor-65"
    end

    test "toggles household vs personal scope pill", %{conn: conn} do
      owner = register_user!()
      peer = share_household!(owner, register_user!())

      owner_item = BankingFixtures.create_plaid_item!(owner)
      owner_acc = BankingFixtures.create_account!(owner_item, %{name: "Owner Card"})

      peer_item = BankingFixtures.create_plaid_item!(peer)
      peer_acc = BankingFixtures.create_account!(peer_item, %{name: "Peer Card"})

      BankingFixtures.create_transaction!(owner_acc, %{
        merchant_name: "Owner Charge",
        amount: 1200
      })

      BankingFixtures.create_transaction!(peer_acc, %{merchant_name: "Peer Charge", amount: 3400})

      {:ok, view, html} = conn |> log_in_user(owner) |> live("/transactions")
      assert html =~ "Owner Charge"
      assert html =~ "Peer Charge"

      personal_html =
        view
        |> element("button[phx-value-scope='scope_personal']")
        |> render_click()

      assert personal_html =~ "Owner Charge"
      refute personal_html =~ "Peer Charge"
    end

    test "sorts by amount and applies filter bar controls", %{conn: conn} do
      user = register_user!()
      item = BankingFixtures.create_plaid_item!(user)
      account = BankingFixtures.create_account!(item, %{name: "Checking"})

      BankingFixtures.create_transaction!(account, %{
        amount: 500,
        date: ~D[2026-04-01],
        merchant_name: "Alpha Coffee",
        is_pending: true
      })

      BankingFixtures.create_transaction!(account, %{
        amount: 9500,
        date: ~D[2026-04-02],
        merchant_name: "Beta Grocery",
        is_pending: false
      })

      {:ok, view, _html} = conn |> log_in_user(user) |> live("/transactions")

      sorted_html =
        view
        |> element("th a", "Amount")
        |> render_click()

      assert sorted_html =~ "Amount ↓"
      {beta_pos, _} = :binary.match(sorted_html, "Beta Grocery")
      {alpha_pos, _} = :binary.match(sorted_html, "Alpha Coffee")
      assert beta_pos < alpha_pos

      filtered_html =
        view
        |> form("#transaction-sheet-filters", %{
          "merchant_query" => "Beta",
          "include_pending" => "false"
        })
        |> render_submit()

      assert filtered_html =~ "Beta Grocery"
      refute filtered_html =~ "Alpha Coffee"
    end
  end

  describe "/views/:id dispatcher, SavedView hydration, lazy upcast, and PubSub banner" do
    test "redirects /views/:id by template_id and handles missing/unauthorized views safely", %{
      conn: conn
    } do
      owner = register_user!()
      stranger = register_user!()

      sheet_view =
        Workspace.create_saved_view!(
          %{
            name: "Coffee Sheet",
            template_id: :transaction_sheet,
            params: %{"merchant_query" => "Coffee"},
            scope: :personal
          },
          actor: owner
        )

      budget_view =
        Workspace.create_saved_view!(
          %{
            name: "Monthly Budget",
            template_id: :budget_pacing,
            scope: :personal
          },
          actor: owner
        )

      expected_to = "/transactions?view_id=#{sheet_view.id}"

      assert {:error, {:live_redirect, %{to: ^expected_to}}} =
               conn |> log_in_user(owner) |> live("/views/#{sheet_view.id}")

      assert {:error, {:live_redirect, %{to: "/dashboard"}}} =
               conn |> log_in_user(owner) |> live("/views/#{budget_view.id}")

      assert {:error, {:live_redirect, %{to: "/transactions"}}} =
               conn |> log_in_user(stranger) |> live("/views/#{sheet_view.id}")
    end

    test "hydrates from SavedView and lazily upcasts a legacy schema_version 0 row", %{conn: conn} do
      user = register_user!()
      item = BankingFixtures.create_plaid_item!(user)
      account = BankingFixtures.create_account!(item, %{name: "Checking"})

      BankingFixtures.create_transaction!(account, %{
        amount: 700,
        date: ~D[2026-02-15],
        merchant_name: "Starbucks"
      })

      BankingFixtures.create_transaction!(account, %{
        amount: 4500,
        date: ~D[2026-02-16],
        merchant_name: "Hardware Store"
      })

      view =
        Workspace.create_saved_view!(
          %{name: "Legacy Coffee", template_id: :transaction_sheet},
          actor: user
        )

      legacy_params = %{
        "date_from" => "2026-02-01",
        "search" => "Starbucks",
        "sort_by" => "date"
      }

      from(sv in SavedView, where: sv.id == ^view.id)
      |> Repo.update_all([set: [schema_version: 0, params: legacy_params]], prefix: "core")

      {:ok, _lv, html} = conn |> log_in_user(user) |> live("/transactions?view_id=#{view.id}")

      assert html =~ "Starbucks"
      refute html =~ "Hardware Store"
      assert html =~ "v0"
    end

    test "surfaces clickable View updated — Apply banner on PubSub update and applies on click",
         %{
           conn: conn
         } do
      user = register_user!()
      item = BankingFixtures.create_plaid_item!(user)
      account = BankingFixtures.create_account!(item, %{name: "Checking"})

      BankingFixtures.create_transaction!(account, %{
        amount: 600,
        date: ~D[2026-05-01],
        merchant_name: "Cafe Mocha"
      })

      BankingFixtures.create_transaction!(account, %{
        amount: 8000,
        date: ~D[2026-05-02],
        merchant_name: "Delta Airlines"
      })

      saved_view =
        Workspace.upsert_saved_view!(
          %{
            name: "Trip Watch",
            template_id: :transaction_sheet,
            params: %{"merchant_query" => "Cafe"},
            scope: :personal
          },
          actor: user
        )

      {:ok, lv, html} =
        conn |> log_in_user(user) |> live("/transactions?view_id=#{saved_view.id}")

      assert html =~ "Cafe Mocha"
      refute html =~ "Delta Airlines"
      refute has_element?(lv, "#saved-view-updated-banner")

      # Update via upsert_saved_view (same path as AshAi MCP tool)
      Workspace.upsert_saved_view!(
        %{
          name: "Trip Watch",
          template_id: :transaction_sheet,
          params: %{"merchant_query" => "Delta"},
          pinned: true
        },
        actor: user
      )

      # Banner appears without jolting current table rows
      assert render(lv) =~ "View updated — Apply"
      assert has_element?(lv, "#saved-view-updated-banner")
      assert render(lv) =~ "Cafe Mocha"
      refute render(lv) =~ "Delta Airlines"

      # Clicking Apply re-hydrates the updated SavedView filters
      applied_html =
        lv
        |> element("#saved-view-updated-banner button", "Apply")
        |> render_click()

      assert applied_html =~ "Delta Airlines"
      refute applied_html =~ "Cafe Mocha"
      refute has_element?(lv, "#saved-view-updated-banner")
    end
  end
end
