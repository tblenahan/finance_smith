defmodule FinanceSmithWeb.SavedViewRedirectLive do
  @moduledoc """
  Dispatcher LiveView for `/views/:id` that authorizes the requested `SavedView`
  against the current actor and redirects to the template's canonical route.
  """
  use FinanceSmithWeb, :live_view

  alias FinanceSmith.Workspace
  alias FinanceSmith.Workspace.SavedView

  @uuid_regex ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    user = socket.assigns.current_user

    if valid_uuid?(id) do
      case Workspace.get_saved_view_by_id(id, actor: user) do
        {:ok, %SavedView{template_id: :transaction_sheet, id: view_id}} ->
          {:ok, push_navigate(socket, to: ~p"/transactions?#{%{view_id: view_id}}")}

        {:ok, %SavedView{template_id: template_id}} ->
          {:ok,
           socket
           |> put_flash(
             :info,
             "The #{template_id} template has not yet been constructed. Returning to The Ledger."
           )
           |> push_navigate(to: ~p"/dashboard")}

        {:error, _reason} ->
          {:ok,
           socket
           |> put_flash(:error, "We have a... discrepancy. The requested view does not exist.")
           |> push_navigate(to: ~p"/transactions")}
      end
    else
      {:ok,
       socket
       |> put_flash(:error, "We have a... discrepancy. The requested view does not exist.")
       |> push_navigate(to: ~p"/transactions")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="py-12 text-center font-mono text-xs text-gray-500">
      Routing to saved view...
    </div>
    """
  end

  defp valid_uuid?(value) when is_binary(value), do: Regex.match?(@uuid_regex, value)
  defp valid_uuid?(_), do: false
end
