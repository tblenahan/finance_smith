defmodule FinanceSmithWeb.TransactionSheetLive do
  @moduledoc """
  Read-only, high-density, offset-paginated transaction sheet LiveView bound to
  `FinanceSmith.Workspace.ViewParams.TransactionSheet`.

  Supports loading and lazily upcasting persisted `:transaction_sheet` SavedViews
  via `?view_id=<uuid>`, toggling `:household` / `:personal` scope, filtering and
  sorting directly against Postgres, and receiving actor/household-scoped PubSub
  updates with a non-disruptive "View updated — Apply" banner.
  """
  use FinanceSmithWeb, :live_view

  alias FinanceSmith.Banking
  alias FinanceSmith.Banking.PlaidItem
  alias FinanceSmith.Workspace
  alias FinanceSmith.Workspace.SavedView
  alias FinanceSmith.Workspace.ViewParams.TransactionSheet
  alias FinanceSmithWeb.{MoneyFormat, ViewScope}

  require Ash.Query
  require Logger

  @page_size 50
  @max_page_num 10_000
  @uuid_regex ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  @valid_sort_by %{
    "posted_at" => :posted_at,
    "amount" => :amount,
    "merchant_name" => :merchant_name
  }
  @valid_sort_dir %{"asc" => :asc, "desc" => :desc}

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user
    view_scope = ViewScope.default_scope(user)
    scope = ViewScope.parse_scope(view_scope)

    if connected?(socket) do
      FinanceSmithWeb.Endpoint.subscribe("saved_view:user:#{user.id}")

      if user.household_id do
        FinanceSmithWeb.Endpoint.subscribe("saved_view:household:#{user.household_id}")
      end

      FinanceSmithWeb.Endpoint.subscribe("transaction:created")
      FinanceSmithWeb.Endpoint.subscribe("transaction:updated")
    end

    socket =
      socket
      |> assign(:page_title, "Transactions")
      |> assign(:current_nav, :transactions)
      |> assign(:current_user, user)
      |> assign(:view_scope, view_scope)
      |> assign(:scope, scope)
      |> assign(:active_view, nil)
      |> assign(:stale_saved_view, nil)
      |> assign(:saved_views, list_sheet_saved_views(user))
      |> assign(:all_accounts, list_ui_accounts(user))
      |> assign(:categories, list_ui_categories(user))
      |> assign(:filters, %TransactionSheet{})
      |> assign(:raw_url_params, %{})
      |> assign(:page_num, 1)
      |> assign(:empty_sheet?, true)
      |> assign(:tx_refresh_timer, nil)
      |> assign(:total_count, 0)
      |> assign(:total_pages, 1)
      |> assign(:range_start, 0)
      |> assign(:range_end, 0)
      |> assign(:filter_error, nil)
      |> assign(:load_error, nil)
      |> stream_configure(:transactions, dom_id: &"txn-#{&1.id}")
      |> stream(:transactions, [], reset: true)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    user = socket.assigns.current_user
    {active_view, base_filters, socket} = resolve_active_view(socket, params["view_id"], user)
    scope = resolve_scope(params["scope"], active_view, socket.assigns.scope, user)
    view_scope = if scope == :household, do: "scope_household", else: "scope_personal"
    {filters, filter_error} = overlay_url_filters(base_filters, params)
    requested_page = parse_page(params["page"])

    socket =
      socket
      |> assign(:active_view, active_view)
      |> assign(:scope, scope)
      |> assign(:view_scope, view_scope)
      |> assign(:filters, filters)
      |> assign(:raw_url_params, params)
      |> assign(:filter_error, filter_error)
      |> assign(
        :stale_saved_view,
        reconcile_stale_banner(socket.assigns.stale_saved_view, active_view)
      )
      |> maybe_load_sheet_page(requested_page)

    {:noreply, socket}
  end

  @impl true
  def handle_event("change_view_scope", %{"scope" => raw_scope}, socket)
      when is_binary(raw_scope) do
    user = socket.assigns.current_user

    case ViewScope.validate_scope(raw_scope) do
      {:ok, "scope_household"} when not is_nil(user.household_id) ->
        patch_params =
          socket.assigns.raw_url_params
          |> Map.put("scope", "household")
          |> Map.delete("page")

        {:noreply, push_patch(socket, to: ~p"/transactions?#{patch_params}")}

      {:ok, "scope_personal"} ->
        patch_params =
          socket.assigns.raw_url_params
          |> Map.put("scope", "personal")
          |> Map.delete("page")

        {:noreply, push_patch(socket, to: ~p"/transactions?#{patch_params}")}

      _other ->
        {:noreply,
         put_flash(socket, :error, "We have a... discrepancy. The selected scope is invalid.")}
    end
  end

  def handle_event("select_saved_view", %{"view_id" => ""}, socket) do
    {:noreply,
     socket
     |> assign(:stale_saved_view, nil)
     |> push_patch(to: ~p"/transactions")}
  end

  def handle_event("select_saved_view", %{"view_id" => view_id}, socket)
      when is_binary(view_id) do
    if valid_uuid?(view_id) do
      {:noreply,
       socket
       |> assign(:stale_saved_view, nil)
       |> push_patch(to: ~p"/transactions?#{%{view_id: view_id}}")}
    else
      {:noreply, push_patch(socket, to: ~p"/transactions")}
    end
  end

  def handle_event("apply_filters", form_params, socket) do
    next_query = build_filter_query(form_params, socket.assigns)
    {:noreply, push_patch(socket, to: build_transactions_path(next_query))}
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply,
     socket
     |> assign(:stale_saved_view, nil)
     |> push_patch(to: ~p"/transactions")}
  end

  def handle_event("apply_updated_saved_view", _params, socket) do
    case socket.assigns.stale_saved_view || socket.assigns.active_view do
      %SavedView{id: view_id} ->
        {:noreply,
         socket
         |> assign(:stale_saved_view, nil)
         |> push_patch(to: ~p"/transactions?#{%{view_id: view_id}}")}

      nil ->
        {:noreply, assign(socket, :stale_saved_view, nil)}
    end
  end

  def handle_event("dismiss_updated_saved_view", _params, socket) do
    {:noreply, assign(socket, :stale_saved_view, nil)}
  end

  @impl true
  def handle_info(
        %{
          topic: "saved_view:" <> _rest,
          payload: %Ash.Notifier.Notification{data: %SavedView{} = notif_view} = notification
        },
        socket
      ) do
    user = socket.assigns.current_user
    action_type = notification.action && notification.action.type

    socket =
      socket
      |> assign(:saved_views, list_sheet_saved_views(user))
      |> handle_active_view_notification(notif_view.id, action_type, user)

    {:noreply, socket}
  end

  def handle_info(%{topic: "transaction:created", payload: %Ash.Notifier.Notification{}}, socket) do
    {:noreply, schedule_tx_refresh(socket)}
  end

  def handle_info(%{topic: "transaction:updated", payload: %Ash.Notifier.Notification{}}, socket) do
    {:noreply, schedule_tx_refresh(socket)}
  end

  def handle_info(:flush_tx_refresh, socket) do
    {:noreply,
     socket
     |> assign(:tx_refresh_timer, nil)
     |> maybe_load_sheet_page(socket.assigns.page_num)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    scoped_accounts =
      filter_accounts_for_scope(assigns.all_accounts, assigns.scope, assigns.current_user)

    pinned_views = Enum.filter(assigns.saved_views, & &1.pinned)

    assigns =
      assigns
      |> assign(:scoped_accounts, scoped_accounts)
      |> assign(:pinned_views, pinned_views)
      |> assign(:page_numbers, page_window(assigns.page_num, assigns.total_pages))

    ~H"""
    <div class="space-y-5">
      <%!-- Header + Scope Toggle Pill --%>
      <div class="flex flex-wrap items-end justify-between gap-4 border-b border-gray-800 pb-4">
        <div>
          <h1 class="text-2xl font-semibold tracking-tight text-gray-100">Transactions</h1>
          <p class="mt-1 font-mono text-xs text-gray-500">
            Read-only Smart Sheet · Plaid-signed USD filters (+ outflow / - inflow)
          </p>
        </div>

        <div class="flex flex-wrap items-center gap-3">
          <div
            role="group"
            aria-label="Transaction scope"
            class="inline-flex overflow-hidden rounded border border-gray-800 bg-gray-950 font-mono text-[10px] uppercase tracking-widest"
          >
            <button
              :if={@current_user.household_id}
              type="button"
              phx-click="change_view_scope"
              phx-value-scope="scope_household"
              aria-pressed={@scope == :household}
              class={[
                "px-3 py-1.5 transition-colors",
                (@scope == :household && "bg-emerald-500/15 text-emerald-400") ||
                  "text-gray-500 hover:text-gray-300"
              ]}
            >
              Household
            </button>
            <button
              type="button"
              phx-click="change_view_scope"
              phx-value-scope="scope_personal"
              aria-pressed={@scope == :personal}
              class={[
                "border-l border-gray-800 px-3 py-1.5 transition-colors",
                (@scope == :personal && "bg-emerald-500/15 text-emerald-400") ||
                  "text-gray-500 hover:text-gray-300"
              ]}
            >
              Personal
            </button>
          </div>
        </div>
      </div>

      <%!-- SavedView Switcher & Pinned Quick-Chips --%>
      <section class="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-gray-800 bg-gray-950 px-4 py-2.5">
        <div class="flex flex-wrap items-center gap-3">
          <span class="font-mono text-[10px] uppercase tracking-widest text-gray-500">
            Saved Views
          </span>
          <form id="saved-view-picker" phx-change="select_saved_view" class="flex items-center">
            <.input
              type="select"
              name="view_id"
              id="saved-view-select"
              value={@active_view && @active_view.id}
              prompt="Default Sheet"
              options={Enum.map(@saved_views, &{saved_view_option_label(&1), &1.id})}
              class="w-60 max-w-full rounded border border-gray-800 bg-gray-900 px-2 py-1 font-mono text-xs text-gray-200 focus:border-emerald-500 focus:outline-none"
            />
          </form>

          <.badge
            :if={@active_view}
            color="gray"
            variant="outline"
            class="border-gray-700 bg-black font-mono text-[10px] uppercase tracking-widest text-gray-400"
          >
            {@active_view.scope} · v{@active_view.schema_version}
          </.badge>
        </div>

        <div :if={@pinned_views != []} class="flex flex-wrap items-center gap-2">
          <.link
            :for={view <- @pinned_views}
            patch={~p"/transactions?#{%{view_id: view.id}}"}
            class={[
              "rounded border px-2 py-1 font-mono text-[10px] uppercase tracking-widest transition-colors",
              (@active_view && @active_view.id == view.id &&
                 "border-emerald-500 bg-emerald-500/10 text-emerald-400") ||
                "border-gray-800 bg-black text-gray-400 hover:border-gray-600 hover:text-gray-200"
            ]}
          >
            {view.name}
          </.link>
        </div>
      </section>

      <%!-- Live SavedView PubSub Update Banner --%>
      <div
        :if={@stale_saved_view}
        id="saved-view-updated-banner"
        role="status"
        class="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-emerald-500/50 bg-emerald-500/10 px-4 py-2.5"
      >
        <p class="font-mono text-xs text-emerald-300">
          View updated — Apply to load the latest saved parameters for "{@stale_saved_view.name}".
        </p>
        <div class="flex items-center gap-2">
          <.button
            type="button"
            size="xs"
            color="gray"
            variant="outline"
            phx-click="apply_updated_saved_view"
            class="border-emerald-500 bg-gray-950 font-mono text-[10px] uppercase tracking-widest text-emerald-400 hover:bg-emerald-500/20"
          >
            Apply
          </.button>
          <.button
            type="button"
            size="xs"
            color="gray"
            variant="outline"
            phx-click="dismiss_updated_saved_view"
            class="border-gray-700 bg-gray-950 font-mono text-[10px] uppercase tracking-widest text-gray-400 hover:text-gray-200"
          >
            Dismiss
          </.button>
        </div>
      </div>

      <%!-- Filter Bar Bound to ViewParams.TransactionSheet --%>
      <section class="rounded-lg border border-gray-800 bg-gray-950 px-4 py-3">
        <form
          id="transaction-sheet-filters"
          phx-change="apply_filters"
          phx-submit="apply_filters"
          class="flex flex-wrap items-end gap-3"
        >
          <div class="flex flex-col gap-1">
            <label
              for="filter-merchant-query"
              class="font-mono text-[10px] uppercase tracking-widest text-gray-500"
            >
              Merchant
            </label>
            <.input
              id="filter-merchant-query"
              type="search"
              name="merchant_query"
              value={@filters.merchant_query || ""}
              placeholder="Search merchant..."
              phx-debounce="300"
              class="w-44 rounded border border-gray-800 bg-black px-2 py-1.5 font-mono text-xs text-gray-100 placeholder-gray-600 focus:border-emerald-500 focus:outline-none"
            />
          </div>

          <div class="flex flex-col gap-1">
            <label
              for="filter-start-date"
              class="font-mono text-[10px] uppercase tracking-widest text-gray-500"
            >
              Start Date
            </label>
            <.input
              id="filter-start-date"
              type="date"
              name="start_date"
              value={format_date_value(@filters.start_date)}
              class="w-36 rounded border border-gray-800 bg-black px-2 py-1.5 font-mono text-xs text-gray-200 focus:border-emerald-500 focus:outline-none"
            />
          </div>

          <div class="flex flex-col gap-1">
            <label
              for="filter-end-date"
              class="font-mono text-[10px] uppercase tracking-widest text-gray-500"
            >
              End Date
            </label>
            <.input
              id="filter-end-date"
              type="date"
              name="end_date"
              value={format_date_value(@filters.end_date)}
              class="w-36 rounded border border-gray-800 bg-black px-2 py-1.5 font-mono text-xs text-gray-200 focus:border-emerald-500 focus:outline-none"
            />
          </div>

          <div class="flex flex-col gap-1">
            <label
              for="filter-min-amount"
              class="font-mono text-[10px] uppercase tracking-widest text-gray-500"
            >
              Min USD
            </label>
            <.input
              id="filter-min-amount"
              type="text"
              name="min_amount"
              value={format_decimal_value(@filters.min_amount)}
              placeholder="-100.00"
              phx-debounce="400"
              class="w-24 rounded border border-gray-800 bg-black px-2 py-1.5 font-mono text-xs text-gray-100 placeholder-gray-600 focus:border-emerald-500 focus:outline-none"
            />
          </div>

          <div class="flex flex-col gap-1">
            <label
              for="filter-max-amount"
              class="font-mono text-[10px] uppercase tracking-widest text-gray-500"
            >
              Max USD
            </label>
            <.input
              id="filter-max-amount"
              type="text"
              name="max_amount"
              value={format_decimal_value(@filters.max_amount)}
              placeholder="250.00"
              phx-debounce="400"
              class="w-24 rounded border border-gray-800 bg-black px-2 py-1.5 font-mono text-xs text-gray-100 placeholder-gray-600 focus:border-emerald-500 focus:outline-none"
            />
          </div>

          <%!-- Accounts Multi-Select --%>
          <details class="relative">
            <summary class="cursor-pointer list-none rounded border border-gray-800 bg-black px-3 py-1.5 font-mono text-[10px] uppercase tracking-widest text-gray-300 hover:border-gray-600">
              Accounts ({length(@filters.account_ids)})
            </summary>
            <div class="absolute left-0 z-20 mt-1 max-h-56 w-60 overflow-y-auto rounded border border-gray-800 bg-gray-950 p-2 space-y-1">
              <input type="hidden" name="account_ids[]" value="" />
              <p :if={@scoped_accounts == []} class="px-1 py-1 font-mono text-[10px] text-gray-600">
                No accounts
              </p>
              <label
                :for={account <- @scoped_accounts}
                class="flex cursor-pointer items-center gap-2 rounded px-1.5 py-1 text-xs text-gray-300 hover:bg-gray-900"
              >
                <input
                  type="checkbox"
                  name="account_ids[]"
                  value={account.id}
                  checked={account.id in @filters.account_ids}
                  class="rounded border-gray-700 bg-black text-emerald-500 focus:ring-emerald-500"
                />
                <span class="truncate">
                  {account.name}
                  <span :if={account.mask} class="font-mono text-gray-500">···{account.mask}</span>
                </span>
              </label>
            </div>
          </details>

          <%!-- Categories Multi-Select --%>
          <details class="relative">
            <summary class="cursor-pointer list-none rounded border border-gray-800 bg-black px-3 py-1.5 font-mono text-[10px] uppercase tracking-widest text-gray-300 hover:border-gray-600">
              Categories ({length(@filters.category_ids)})
            </summary>
            <div class="absolute left-0 z-20 mt-1 max-h-56 w-60 overflow-y-auto rounded border border-gray-800 bg-gray-950 p-2 space-y-1">
              <input type="hidden" name="category_ids[]" value="" />
              <p :if={@categories == []} class="px-1 py-1 font-mono text-[10px] text-gray-600">
                No categories
              </p>
              <label
                :for={category <- @categories}
                class="flex cursor-pointer items-center gap-2 rounded px-1.5 py-1 text-xs text-gray-300 hover:bg-gray-900"
              >
                <input
                  type="checkbox"
                  name="category_ids[]"
                  value={category.id}
                  checked={category.id in @filters.category_ids}
                  class="rounded border-gray-700 bg-black text-emerald-500 focus:ring-emerald-500"
                />
                <span class="truncate">{category.name}</span>
              </label>
            </div>
          </details>

          <label class="flex cursor-pointer items-center gap-2 pb-1.5 font-mono text-[10px] uppercase tracking-widest text-gray-400">
            <input type="hidden" name="include_pending" value="false" />
            <input
              id="filter-include-pending"
              type="checkbox"
              name="include_pending"
              value="true"
              checked={@filters.include_pending}
              class="rounded border-gray-700 bg-black text-emerald-500 focus:ring-emerald-500"
            />
            Pending
          </label>

          <div class="flex items-center gap-2 pb-0.5">
            <.button
              type="submit"
              size="xs"
              color="gray"
              variant="outline"
              class="border-gray-700 bg-black font-mono text-[10px] uppercase tracking-widest text-gray-200 hover:border-emerald-500 hover:text-emerald-400"
            >
              Filter
            </.button>
            <.button
              type="button"
              size="xs"
              color="gray"
              variant="outline"
              phx-click="clear_filters"
              class="border-gray-800 bg-black font-mono text-[10px] uppercase tracking-widest text-gray-500 hover:border-gray-600 hover:text-gray-200"
            >
              Clear
            </.button>
          </div>
        </form>

        <p :if={@filter_error} class="mt-2 font-mono text-xs text-red-400">
          {@filter_error}
        </p>
      </section>

      <%!-- High-Density Read-Only Semantic HEEx Ledger Table --%>
      <section class="overflow-hidden rounded-lg border border-gray-800 bg-gray-950">
        <div :if={@load_error} class="px-4 py-8 text-center font-mono text-xs text-red-400">
          {@load_error}
        </div>

        <div :if={is_nil(@load_error)} class="max-h-[68vh] w-full overflow-x-auto overflow-y-auto">
          <table class="w-full whitespace-nowrap text-left text-xs">
            <thead class="sticky top-0 z-10 border-b border-gray-800 bg-gray-900">
              <tr>
                <th scope="col" class="px-3 py-2.5">
                  <.link
                    patch={sort_path(@raw_url_params, @filters, :posted_at)}
                    class="inline-flex items-center gap-1 font-mono text-[10px] uppercase tracking-widest text-gray-400 hover:text-emerald-400"
                  >
                    Date {sort_indicator(@filters, :posted_at)}
                  </.link>
                </th>
                <th scope="col" class="px-3 py-2.5">
                  <.link
                    patch={sort_path(@raw_url_params, @filters, :merchant_name)}
                    class="inline-flex items-center gap-1 font-mono text-[10px] uppercase tracking-widest text-gray-400 hover:text-emerald-400"
                  >
                    Merchant {sort_indicator(@filters, :merchant_name)}
                  </.link>
                </th>
                <th
                  scope="col"
                  class="px-3 py-2.5 font-mono text-[10px] uppercase tracking-widest text-gray-400"
                >
                  Category
                </th>
                <th
                  scope="col"
                  class="px-3 py-2.5 font-mono text-[10px] uppercase tracking-widest text-gray-400"
                >
                  Account
                </th>
                <th scope="col" class="px-3 py-2.5 text-right">
                  <.link
                    patch={sort_path(@raw_url_params, @filters, :amount)}
                    class="inline-flex items-center justify-end gap-1 font-mono text-[10px] uppercase tracking-widest text-gray-400 hover:text-emerald-400"
                  >
                    Amount {sort_indicator(@filters, :amount)}
                  </.link>
                </th>
              </tr>
            </thead>
            <tbody
              id="transaction-sheet-rows"
              phx-update="stream"
              class="divide-y divide-gray-800/60"
            >
              <tr
                :for={{dom_id, txn} <- @streams.transactions}
                id={dom_id}
                class="transition-colors hover:bg-gray-900/40"
              >
                <td class="px-3 py-2 font-mono text-xs text-gray-400">
                  {Calendar.strftime(txn.date, "%Y-%m-%d")}
                </td>
                <td class="px-3 py-2 text-gray-200">
                  {txn.merchant_name || "—"}
                  <span
                    :if={txn.is_pending}
                    class="ml-1.5 rounded border border-gray-700 bg-black px-1.5 py-0.5 font-mono text-[9px] uppercase tracking-widest text-gray-400"
                  >
                    pending
                  </span>
                </td>
                <td class="px-3 py-2 font-mono text-[10px] uppercase tracking-wider text-gray-400">
                  {meta_category_name(txn)}
                </td>
                <td class="px-3 py-2 text-gray-400">
                  {txn.account && txn.account.name}
                  <span :if={txn.account && txn.account.mask} class="font-mono text-gray-600">
                    ···{txn.account.mask}
                  </span>
                </td>
                <td class={["px-3 py-2 text-right font-mono text-xs", amount_class(txn.amount)]}>
                  {MoneyFormat.format(txn.amount, style: :signed)}
                </td>
              </tr>
            </tbody>
          </table>

          <div :if={@empty_sheet?} id="transaction-sheet-empty" class="px-4 py-14 text-center">
            <p class="font-mono text-sm text-gray-500">
              There is no data here. Only an anomaly.
            </p>
            <p class="mt-1 font-mono text-xs text-gray-600">
              Adjust the filters or switch scope to populate the ledger.
            </p>
          </div>
        </div>

        <%!-- Offset Pagination Footer --%>
        <div class="flex flex-wrap items-center justify-between gap-3 border-t border-gray-800 bg-black px-4 py-2.5 font-mono text-[10px] uppercase tracking-widest">
          <div class="text-gray-500">
            <%= if @total_count > 0 do %>
              Showing {@range_start}–{@range_end} of {@total_count}
            <% else %>
              0 total
            <% end %>
          </div>

          <div class="flex flex-wrap items-center gap-1.5">
            <%= if @page_num > 1 do %>
              <.link
                patch={page_path(@raw_url_params, @page_num - 1)}
                class="rounded border border-gray-700 bg-gray-950 px-2.5 py-1 text-gray-300 hover:border-emerald-500 hover:text-emerald-400"
              >
                ← Previous
              </.link>
            <% else %>
              <span class="cursor-not-allowed rounded border border-gray-800 px-2.5 py-1 text-gray-700">
                ← Previous
              </span>
            <% end %>

            <.link
              :for={num <- @page_numbers}
              patch={page_path(@raw_url_params, num)}
              aria-current={if num == @page_num, do: "page"}
              class={[
                "rounded border px-2.5 py-1 transition-colors",
                (num == @page_num && "border-emerald-500 bg-emerald-500/15 text-emerald-400") ||
                  "border-gray-800 bg-gray-950 text-gray-400 hover:border-gray-600 hover:text-gray-200"
              ]}
            >
              {num}
            </.link>

            <%= if @page_num < @total_pages do %>
              <.link
                patch={page_path(@raw_url_params, @page_num + 1)}
                class="rounded border border-gray-700 bg-gray-950 px-2.5 py-1 text-gray-300 hover:border-emerald-500 hover:text-emerald-400"
              >
                Next →
              </.link>
            <% else %>
              <span class="cursor-not-allowed rounded border border-gray-800 px-2.5 py-1 text-gray-700">
                Next →
              </span>
            <% end %>
          </div>
        </div>
      </section>
    </div>
    """
  end

  # --- Active SavedView Resolution & PubSub ----------------------------------

  defp resolve_active_view(socket, nil, _user), do: {nil, %TransactionSheet{}, socket}
  defp resolve_active_view(socket, "", _user), do: {nil, %TransactionSheet{}, socket}

  defp resolve_active_view(socket, view_id, user) do
    if valid_uuid?(view_id) do
      case Workspace.get_saved_view_by_id(view_id, actor: user) do
        {:ok, %SavedView{template_id: :transaction_sheet} = view} ->
          hydrate_active_view(socket, view)

        {:ok, %SavedView{template_id: other}} ->
          {nil, %TransactionSheet{},
           put_flash(
             socket,
             :error,
             "We have a... discrepancy. That view belongs to #{other}, not transaction_sheet."
           )}

        {:error, _reason} ->
          {nil, %TransactionSheet{},
           put_flash(
             socket,
             :error,
             "We have a... discrepancy. The requested view does not exist."
           )}
      end
    else
      {nil, %TransactionSheet{},
       put_flash(socket, :error, "We have a... discrepancy. The view identifier is malformed.")}
    end
  end

  defp hydrate_active_view(socket, view) do
    case SavedView.hydrate_params(view) do
      {:ok, %TransactionSheet{} = sheet} ->
        {view, sheet, socket}

      {:error, _reason} ->
        {view, %TransactionSheet{},
         put_flash(
           socket,
           :error,
           "We have a... discrepancy. View parameters could not be reconstructed; defaults engaged."
         )}
    end
  end

  defp reconcile_stale_banner(nil, _active_view), do: nil
  defp reconcile_stale_banner(_stale, nil), do: nil

  defp reconcile_stale_banner(
         %SavedView{id: stale_id} = stale,
         %SavedView{id: active_id} = active
       )
       when stale_id == active_id do
    if DateTime.compare(stale.updated_at, active.updated_at) == :gt, do: stale, else: nil
  end

  defp reconcile_stale_banner(_stale, _active_view), do: nil

  defp handle_active_view_notification(
         %{assigns: %{active_view: %SavedView{id: active_id}}} = socket,
         notif_id,
         action_type,
         user
       )
       when active_id == notif_id do
    if action_type == :destroy do
      revoke_active_view(socket)
    else
      case Workspace.get_saved_view_by_id(active_id, actor: user) do
        {:ok, %SavedView{template_id: :transaction_sheet} = fresh_view} ->
          assign(socket, :stale_saved_view, fresh_view)

        _other ->
          revoke_active_view(socket)
      end
    end
  end

  defp handle_active_view_notification(socket, _notif_id, _action_type, _user), do: socket

  defp revoke_active_view(socket) do
    socket
    |> assign(:active_view, nil)
    |> assign(:stale_saved_view, nil)
    |> put_flash(
      :info,
      "The active view is no longer accessible. Returning to default parameters."
    )
  end

  defp schedule_tx_refresh(%{assigns: %{tx_refresh_timer: nil}} = socket) do
    timer = Process.send_after(self(), :flush_tx_refresh, 150)
    assign(socket, :tx_refresh_timer, timer)
  end

  defp schedule_tx_refresh(socket), do: socket

  # --- Data Loading ----------------------------------------------------------

  defp maybe_load_sheet_page(%{assigns: %{filter_error: err}} = socket, _requested_page)
       when not is_nil(err) do
    socket
    |> stream(:transactions, [], reset: true)
    |> assign(:empty_sheet?, true)
    |> assign(:total_count, 0)
    |> assign(:total_pages, 1)
    |> assign(:page_num, 1)
    |> assign(:range_start, 0)
    |> assign(:range_end, 0)
    |> assign(:load_error, nil)
  end

  defp maybe_load_sheet_page(socket, requested_page) do
    load_sheet_page(socket, requested_page)
  end

  defp load_sheet_page(socket, requested_page) do
    user = socket.assigns.current_user
    filters = socket.assigns.filters

    sheet_args = %{
      start_date: filters.start_date,
      end_date: filters.end_date,
      account_ids: filters.account_ids,
      category_ids: filters.category_ids,
      merchant_query: filters.merchant_query,
      include_pending: filters.include_pending,
      min_amount: filters.min_amount,
      max_amount: filters.max_amount,
      sort_by: filters.sort_by,
      sort_dir: filters.sort_dir,
      scope: socket.assigns.scope
    }

    offset = (requested_page - 1) * @page_size

    case Banking.list_transaction_sheet(sheet_args,
           actor: user,
           page: [limit: @page_size, offset: offset, count: true]
         ) do
      {:ok, %Ash.Page.Offset{} = page} ->
        assign_offset_page(socket, page, sheet_args, requested_page, user)

      {:error, reason} ->
        Logger.warning("[TransactionSheetLive] list_transaction_sheet failed",
          error: inspect(reason)
        )

        socket
        |> stream(:transactions, [], reset: true)
        |> assign(:empty_sheet?, true)
        |> assign(:total_count, 0)
        |> assign(:total_pages, 1)
        |> assign(:page_num, 1)
        |> assign(:range_start, 0)
        |> assign(:range_end, 0)
        |> assign(:load_error, format_sheet_error(reason))
    end
  end

  defp assign_offset_page(socket, page, sheet_args, requested_page, user) do
    total_count = page.count || 0
    total_pages = max(div(total_count + @page_size - 1, @page_size), 1)

    {final_page, final_page_num} =
      if total_count > 0 and requested_page > total_pages do
        clamped_offset = (total_pages - 1) * @page_size

        case Banking.list_transaction_sheet(sheet_args,
               actor: user,
               page: [limit: @page_size, offset: clamped_offset, count: true]
             ) do
          {:ok, clamped_page} -> {clamped_page, total_pages}
          {:error, _} -> {page, total_pages}
        end
      else
        {page, min(requested_page, total_pages)}
      end

    row_count = length(final_page.results)
    range_start = if row_count == 0, do: 0, else: (final_page_num - 1) * @page_size + 1
    range_end = if row_count == 0, do: 0, else: range_start + row_count - 1

    socket
    |> stream(:transactions, final_page.results, reset: true)
    |> assign(:empty_sheet?, row_count == 0)
    |> assign(:total_count, total_count)
    |> assign(:total_pages, total_pages)
    |> assign(:page_num, final_page_num)
    |> assign(:range_start, range_start)
    |> assign(:range_end, range_end)
    |> assign(:load_error, nil)
  end

  defp list_sheet_saved_views(user) do
    case Workspace.list_saved_views(
           actor: user,
           query: [
             filter: [template_id: :transaction_sheet],
             sort: [pinned: :desc, updated_at: :desc, id: :asc]
           ]
         ) do
      {:ok, views} ->
        views

      {:error, reason} ->
        Logger.warning("[TransactionSheetLive] list_saved_views failed", error: inspect(reason))
        []
    end
  end

  defp list_ui_accounts(user) do
    # Explicitly select only [:id, :user_id] on PlaidItem so encrypted access_token is never loaded.
    plaid_item_query = Ash.Query.select(PlaidItem, [:id, :user_id])

    case Banking.list_accounts(
           actor: user,
           query: [load: [plaid_item: plaid_item_query], sort: [name: :asc, id: :asc]]
         ) do
      {:ok, accounts} ->
        accounts

      {:error, reason} ->
        Logger.warning("[TransactionSheetLive] list_accounts failed", error: inspect(reason))
        []
    end
  end

  defp list_ui_categories(user) do
    case Banking.list_meta_categories(actor: user, query: [sort: [name: :asc, id: :asc]]) do
      {:ok, categories} ->
        categories

      {:error, reason} ->
        Logger.warning("[TransactionSheetLive] list_meta_categories failed",
          error: inspect(reason)
        )

        []
    end
  end

  # --- Param Parsing & URL Builders ------------------------------------------

  defp resolve_scope(raw_scope, _active_view, _current_scope, user)
       when raw_scope in ["household", "scope_household"] do
    if user.household_id, do: :household, else: :personal
  end

  defp resolve_scope(raw_scope, _active_view, _current_scope, _user)
       when raw_scope in ["personal", "scope_personal"],
       do: :personal

  defp resolve_scope(_raw_scope, %SavedView{scope: :household}, _current_scope, user) do
    if user.household_id, do: :household, else: :personal
  end

  defp resolve_scope(_raw_scope, %SavedView{scope: :personal}, _current_scope, _user),
    do: :personal

  defp resolve_scope(_raw_scope, _active_view, current_scope, _user), do: current_scope

  defp overlay_url_filters(base, params) do
    {merchant_query, str_err} =
      parse_string_override(params, "merchant_query", base.merchant_query)

    {account_ids, acc_err} =
      parse_uuid_list_override(params, "account_ids", "Accounts", base.account_ids)

    {category_ids, cat_err} =
      parse_uuid_list_override(params, "category_ids", "Categories", base.category_ids)

    {min_amount, min_err} = parse_decimal_override(params, "min_amount", base.min_amount)
    {max_amount, max_err} = parse_decimal_override(params, "max_amount", base.max_amount)

    filters = %{
      base
      | start_date: parse_date_override(params, "start_date", base.start_date),
        end_date: parse_date_override(params, "end_date", base.end_date),
        account_ids: account_ids,
        category_ids: category_ids,
        merchant_query: merchant_query,
        include_pending: parse_bool_override(params, "include_pending", base.include_pending),
        min_amount: min_amount,
        max_amount: max_amount,
        sort_by: Map.get(@valid_sort_by, params["sort_by"], base.sort_by),
        sort_dir: Map.get(@valid_sort_dir, params["sort_dir"], base.sort_dir)
    }

    error =
      str_err || acc_err || cat_err || min_err || max_err || validate_cross_bounds(filters)

    {filters, error}
  end

  defp validate_cross_bounds(filters) do
    cond do
      match?(%Date{}, filters.start_date) and match?(%Date{}, filters.end_date) and
          Date.compare(filters.start_date, filters.end_date) == :gt ->
        "End date must be on or after start date."

      match?(%Decimal{}, filters.min_amount) and match?(%Decimal{}, filters.max_amount) and
          Decimal.compare(filters.min_amount, filters.max_amount) == :gt ->
        "Max USD must be greater than or equal to Min USD."

      true ->
        nil
    end
  end

  defp parse_date_override(params, key, default) do
    if Map.has_key?(params, key) do
      case params[key] do
        "" -> nil
        nil -> nil
        str -> parse_iso_date(str, default)
      end
    else
      default
    end
  end

  defp parse_iso_date(str, default) when is_binary(str) do
    case Date.from_iso8601(str) do
      {:ok, date} -> date
      _ -> default
    end
  end

  defp parse_iso_date(_other, default), do: default

  defp parse_string_override(params, key, default) do
    if Map.has_key?(params, key) do
      parse_bounded_string(params[key])
    else
      {default, nil}
    end
  end

  defp parse_bounded_string(val) when is_binary(val) do
    trimmed = String.trim(val)
    max_len = TransactionSheet.max_merchant_query_length()

    cond do
      trimmed == "" ->
        {nil, nil}

      String.length(trimmed) > max_len ->
        {nil, "We have a... discrepancy. Merchant query cannot exceed #{max_len} characters."}

      true ->
        {trimmed, nil}
    end
  end

  defp parse_bounded_string(_), do: {nil, nil}

  defp parse_bool_override(params, key, default) do
    case params[key] do
      "false" -> false
      "true" -> true
      _ -> default
    end
  end

  defp parse_decimal_override(params, key, default) do
    if Map.has_key?(params, key) do
      parse_decimal_string(params[key])
    else
      {default, nil}
    end
  end

  defp parse_decimal_string(nil), do: {nil, nil}
  defp parse_decimal_string(""), do: {nil, nil}

  defp parse_decimal_string(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {nil, nil}
    else
      case Decimal.parse(trimmed) do
        {dec, ""} ->
          validate_parsed_decimal(dec)

        _ ->
          {nil, "Invalid USD amount: #{trimmed}"}
      end
    end
  end

  defp parse_decimal_string(_other) do
    {nil, "We have a... discrepancy. Invalid USD amount parameter."}
  end

  defp validate_parsed_decimal(dec) do
    case TransactionSheet.validate_decimal_precision(dec, :amount) do
      :ok -> {dec, nil}
      {:error, opts} -> {nil, Keyword.fetch!(opts, :message)}
    end
  end

  defp parse_uuid_list_override(params, key, label, default) do
    if Map.has_key?(params, key) do
      parse_uuid_list(params[key], label)
    else
      {default, nil}
    end
  end

  defp parse_uuid_list(raw, label) do
    max_len = TransactionSheet.max_filter_ids_length()

    list =
      cond do
        is_list(raw) -> Enum.take(raw, max_len + 2)
        is_binary(raw) -> String.split(raw, ",", parts: max_len + 2, trim: true)
        true -> []
      end

    if length(list) > max_len do
      {[], "We have a... discrepancy. #{label} filter cannot exceed #{max_len} items."}
    else
      uuids =
        list
        |> Enum.filter(&valid_uuid?/1)
        |> Enum.uniq()

      {uuids, nil}
    end
  end

  defp parse_page(nil), do: 1

  defp parse_page(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {num, ""} when num >= 1 -> min(num, @max_page_num)
      _ -> 1
    end
  end

  defp parse_page(_), do: 1

  defp build_filter_query(form_params, assigns) do
    active_view = assigns.active_view
    sort_by = Atom.to_string(assigns.filters.sort_by)
    sort_dir = Atom.to_string(assigns.filters.sort_dir)

    %{}
    |> maybe_put_param("view_id", active_view && active_view.id, nil)
    |> maybe_put_param("scope", Atom.to_string(assigns.scope), nil)
    |> maybe_put_param("sort_by", sort_by, "posted_at")
    |> maybe_put_param("sort_dir", sort_dir, "desc")
    |> maybe_put_filter("merchant_query", form_params["merchant_query"], active_view)
    |> maybe_put_filter("start_date", form_params["start_date"], active_view)
    |> maybe_put_filter("end_date", form_params["end_date"], active_view)
    |> maybe_put_filter("min_amount", form_params["min_amount"], active_view)
    |> maybe_put_filter("max_amount", form_params["max_amount"], active_view)
    |> maybe_put_list_filter("account_ids", form_params["account_ids"], active_view)
    |> maybe_put_list_filter("category_ids", form_params["category_ids"], active_view)
    |> maybe_put_pending_filter(form_params["include_pending"], active_view)
  end

  defp maybe_put_filter(map, key, raw_value, active_view) do
    trimmed = if is_binary(raw_value), do: String.trim(raw_value), else: ""

    cond do
      trimmed != "" -> Map.put(map, key, trimmed)
      not is_nil(active_view) -> Map.put(map, key, "")
      true -> map
    end
  end

  defp maybe_put_list_filter(map, key, raw_values, active_view) do
    uuids =
      raw_values
      |> List.wrap()
      |> Enum.filter(&valid_uuid?/1)
      |> Enum.uniq()

    cond do
      uuids != [] -> Map.put(map, key, Enum.join(uuids, ","))
      not is_nil(active_view) -> Map.put(map, key, "")
      true -> map
    end
  end

  defp maybe_put_pending_filter(map, "false", _active_view),
    do: Map.put(map, "include_pending", "false")

  defp maybe_put_pending_filter(map, _val, active_view) when not is_nil(active_view),
    do: Map.put(map, "include_pending", "true")

  defp maybe_put_pending_filter(map, _val, _active_view), do: map

  defp sort_path(raw_params, filters, field) do
    new_dir =
      if filters.sort_by == field do
        if filters.sort_dir == :asc, do: "desc", else: "asc"
      else
        "desc"
      end

    raw_params
    |> Map.put("sort_by", Atom.to_string(field))
    |> Map.put("sort_dir", new_dir)
    |> Map.delete("page")
    |> build_transactions_path()
  end

  defp page_path(raw_params, 1) do
    raw_params
    |> Map.delete("page")
    |> build_transactions_path()
  end

  defp page_path(raw_params, page_num) do
    raw_params
    |> Map.put("page", Integer.to_string(page_num))
    |> build_transactions_path()
  end

  defp build_transactions_path(query) when map_size(query) == 0, do: ~p"/transactions"
  defp build_transactions_path(query), do: ~p"/transactions?#{query}"

  defp maybe_put_param(map, _key, nil, _default), do: map
  defp maybe_put_param(map, _key, value, value), do: map
  defp maybe_put_param(map, key, value, _default), do: Map.put(map, key, value)

  # --- Display Helpers -------------------------------------------------------

  defp sort_indicator(%{sort_by: field, sort_dir: :asc}, field), do: "↑"
  defp sort_indicator(%{sort_by: field, sort_dir: :desc}, field), do: "↓"
  defp sort_indicator(_filters, _field), do: ""

  defp filter_accounts_for_scope(accounts, :personal, user) do
    Enum.filter(accounts, fn account ->
      account.plaid_item && account.plaid_item.user_id == user.id
    end)
  end

  defp filter_accounts_for_scope(accounts, _scope, _user), do: accounts

  defp saved_view_option_label(%SavedView{name: name, pinned: true}), do: "★ #{name}"
  defp saved_view_option_label(%SavedView{name: name}), do: name

  defp page_window(_current, total) when total <= 1, do: [1]

  defp page_window(current, total) do
    first = max(current - 2, 1)
    last = min(current + 2, total)
    Enum.to_list(first..last)
  end

  defp format_date_value(nil), do: ""
  defp format_date_value(%Date{} = date), do: Date.to_iso8601(date)

  defp format_decimal_value(nil), do: ""
  defp format_decimal_value(%Decimal{} = dec), do: Decimal.to_string(dec, :normal)

  defp amount_class(nil), do: "text-gray-400"
  defp amount_class(cents) when cents < 0, do: "text-emerald-500"
  defp amount_class(_cents), do: "text-gray-200"

  defp meta_category_name(%{meta_category: %{name: name}}) when is_binary(name), do: name
  defp meta_category_name(%{meta_category_id: nil}), do: "—"
  defp meta_category_name(_txn), do: "Uncategorized"

  defp format_sheet_error(%Ash.Error.Invalid{errors: errors}) when errors != [] do
    Enum.map_join(errors, "; ", &Exception.message/1)
  end

  defp format_sheet_error(_reason),
    do: "We have a... discrepancy. The ledger could not be queried."

  defp valid_uuid?(value) when is_binary(value), do: Regex.match?(@uuid_regex, value)
  defp valid_uuid?(_), do: false
end
