defmodule FinanceSmithWeb.BudgetsLive.SheetApplyError do
  @moduledoc """
  Carries Smart Sheet apply failure context out of `Ash.transact/3`.

  A Splode error, so `Ash.Error.to_ash_error/3` keeps this struct intact
  instead of collapsing it into an unknown string. `kind` is `:submit` or
  `:destroy`. Submit failures include the Phoenix form that holds the field
  errors; destroy failures only need the row id.

  The message stays free of form params. Do not log this struct: `form`
  holds the row the user was editing.
  """

  use Splode.Error, fields: [:kind, :row_id, :form], class: :invalid

  @impl Exception
  def message(%{kind: kind, row_id: row_id}) do
    "Smart Sheet apply failed (#{kind}) for row #{row_id}"
  end

  def exception(opts) do
    super(Keyword.put(opts, :splode, Ash.Error))
  end
end
