defmodule FinanceSmithWeb.BudgetsLive.SheetRow do
  @moduledoc """
  One Smart Sheet row.

  Fields are defaulted so the template can read them directly. `id` is stable
  for the life of the row: it does not change when the period select changes.
  Dynamically added period rows set `dismissable?` so they can be removed
  before Apply; the create rows for categories that have no target cannot.
  """

  defstruct [
    :id,
    :kind,
    :meta_category_id,
    :category_name,
    :form,
    :target,
    pending_remove?: false,
    destroy_error?: false,
    dismissable?: false,
    period_options: []
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          kind: :create | :update,
          meta_category_id: String.t(),
          category_name: String.t(),
          form: Phoenix.HTML.Form.t(),
          target: term(),
          pending_remove?: boolean(),
          destroy_error?: boolean(),
          dismissable?: boolean(),
          period_options: [{String.t(), String.t()}]
        }
end
