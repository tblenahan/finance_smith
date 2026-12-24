defmodule FinanceSmith.Banking.PlaidClientConfigTest do
  use ExUnit.Case, async: true

  test "Plaid.Client uses supervised Tesla.Adapter.Finch pool instead of Hackney" do
    assert is_pid(Process.whereis(FinanceSmith.PlaidFinch))

    client =
      Plaid.Client.new(%{
        root_uri: "https://sandbox.plaid.com/",
        client_id: "test-client-id",
        secret: "test-secret"
      })

    assert {Tesla.Adapter.Finch, :call, [opts]} = client.adapter
    assert Keyword.fetch!(opts, :name) == FinanceSmith.PlaidFinch
    assert Keyword.fetch!(opts, :receive_timeout) == 30_000
  end
end
