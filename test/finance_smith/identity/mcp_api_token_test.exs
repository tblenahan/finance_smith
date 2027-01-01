defmodule FinanceSmith.Identity.McpApiTokenTest do
  use FinanceSmith.DataCase, async: true

  alias FinanceSmith.Identity
  alias FinanceSmith.Identity.McpApiToken

  require Ash.Query

  defp unique_email, do: "mcp-token-#{System.unique_integer([:positive])}@example.com"

  defp register_user! do
    Identity.register!(unique_email(), "ValidPassword1!", authorize?: false)
  end

  defp issue_token_for!(user, attrs \\ %{}) do
    defaults = %{name: "Local Chat"}

    {:ok, token} =
      Identity.issue_mcp_api_token(Map.merge(defaults, attrs), actor: user)

    {token, token.__metadata__.raw_token}
  end

  describe "McpApiToken issuance, hashing, and policies" do
    test "issues CSPRNG fs_mcp_ token, persists SHA-256 hash only, and ignores spoofed user_id when actor is present" do
      owner = register_user!()
      victim = register_user!()

      {token, raw_token} = issue_token_for!(owner, %{name: "Gemma Host", user_id: victim.id})

      assert String.starts_with?(raw_token, "fs_mcp_")
      assert byte_size(raw_token) >= 40
      assert token.user_id == owner.id
      assert token.token_prefix == String.slice(raw_token, 0, 12)
      assert token.token_hash == McpApiToken.hash_raw_token(raw_token)
      refute token.token_hash == raw_token
      refute String.contains?(token.token_prefix, String.slice(raw_token, 12, 10))

      # Reloaded from DB: raw_token is not persisted anywhere
      {:ok, reloaded} = Identity.get_mcp_api_token_by_id(token.id, actor: owner)
      assert reloaded.user_id == owner.id
      assert reloaded.token_hash == McpApiToken.hash_raw_token(raw_token)
      assert is_nil(reloaded.__metadata__[:raw_token])
    end

    test "enforces actor isolation on read, revoke, and system-only touch_last_used" do
      owner = register_user!()
      stranger = register_user!()

      {token, _raw} = issue_token_for!(owner)

      # Unauthenticated issuance is forbidden
      assert {:error, %Ash.Error.Forbidden{}} =
               Identity.issue_mcp_api_token(%{name: "No Actor", user_id: owner.id})

      # Stranger cannot list or read owner's token
      {:ok, stranger_list} = Identity.list_mcp_api_tokens(actor: stranger)
      assert stranger_list == []

      assert {:error, %Ash.Error.Invalid{}} =
               Identity.get_mcp_api_token_by_id(token.id, actor: stranger)

      # Stranger cannot revoke owner's token
      assert {:error, %Ash.Error.Forbidden{}} =
               Identity.revoke_mcp_api_token(token, actor: stranger)

      # touch_last_used is system-only even for the owner
      assert {:error, %Ash.Error.Forbidden{}} =
               Identity.touch_mcp_api_token_last_used(token, actor: owner)

      # Owner can revoke their own token
      assert {:ok, revoked} = Identity.revoke_mcp_api_token(token, actor: owner)
      assert %DateTime{} = revoked.revoked_at
    end
  end

  describe "authenticate_mcp_token/1" do
    test "fast-rejects malformed values and authenticates valid active tokens" do
      user = register_user!()
      {token, raw_token} = issue_token_for!(user)

      assert {:error, :unauthorized} = Identity.authenticate_mcp_token(nil)
      assert {:error, :unauthorized} = Identity.authenticate_mcp_token("")
      assert {:error, :unauthorized} = Identity.authenticate_mcp_token("Bearer fs_mcp_short")

      assert {:error, :unauthorized} =
               Identity.authenticate_mcp_token("not_prefix_" <> String.duplicate("a", 40))

      assert {:ok, authed_user} = Identity.authenticate_mcp_token(raw_token)
      assert authed_user.id == user.id

      # First auth stamps last_used_at
      {:ok, after_first} = Identity.get_mcp_api_token_by_id(token.id, actor: user)
      assert %DateTime{} = after_first.last_used_at
      first_ts = after_first.last_used_at

      # Subsequent auth within 60s does NOT rewrite last_used_at
      assert {:ok, _} = Identity.authenticate_mcp_token(raw_token)
      {:ok, after_second} = Identity.get_mcp_api_token_by_id(token.id, actor: user)
      assert DateTime.compare(after_second.last_used_at, first_ts) == :eq

      # Backdate last_used_at by 61s -> next auth updates it
      stale_ts = DateTime.utc_now() |> DateTime.add(-61, :second)

      import Ecto.Query

      FinanceSmith.Repo.update_all(
        from(t in "mcp_api_tokens", where: t.id == type(^token.id, :binary_id)),
        [set: [last_used_at: stale_ts]],
        prefix: "core"
      )

      assert {:ok, _} = Identity.authenticate_mcp_token(raw_token)
      {:ok, after_third} = Identity.get_mcp_api_token_by_id(token.id, actor: user)
      assert DateTime.compare(after_third.last_used_at, stale_ts) == :gt
    end

    test "rejects expired, revoked, and locked-out user tokens" do
      user = register_user!()

      # Expired token
      past = DateTime.utc_now() |> DateTime.add(-60, :second)
      {_exp_token, exp_raw} = issue_token_for!(user, %{name: "Expired", expires_at: past})
      assert {:error, :unauthorized} = Identity.authenticate_mcp_token(exp_raw)

      # Revoked token
      {rev_token, rev_raw} = issue_token_for!(user, %{name: "Revoked"})
      {:ok, _} = Identity.revoke_mcp_api_token(rev_token, actor: user)
      assert {:error, :unauthorized} = Identity.authenticate_mcp_token(rev_raw)

      # Active token for locked-out user
      {_lock_token, lock_raw} = issue_token_for!(user, %{name: "Locked User Token"})

      user
      |> Ash.Changeset.for_update(:update, %{})
      |> Ash.Changeset.force_change_attribute(
        :locked_until,
        DateTime.utc_now() |> DateTime.add(300, :second)
      )
      |> Ash.update!(authorize?: false)

      assert {:error, :unauthorized} = Identity.authenticate_mcp_token(lock_raw)
    end
  end

  describe "mix finance_smith.mcp.token CLI task" do
    test "issues, lists, and revokes tokens via Mix.Task" do
      import ExUnit.CaptureIO

      user = register_user!()
      Mix.shell(Mix.Shell.IO)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

      issue_output =
        capture_io(fn ->
          Mix.Tasks.FinanceSmith.Mcp.Token.run([
            "issue",
            "--email",
            user.email,
            "--name",
            "CLI Token",
            "--ttl-days",
            "30"
          ])
        end)

      assert [_, raw_token] = Regex.run(~r/token:\s+(fs_mcp_\S+)/, issue_output)
      assert [_, token_id] = Regex.run(~r/id:\s+([0-9a-f-]{36})/, issue_output)
      assert {:ok, _} = Identity.authenticate_mcp_token(raw_token)

      list_output =
        capture_io(fn ->
          Mix.Tasks.FinanceSmith.Mcp.Token.run(["list", "--email", user.email])
        end)

      assert list_output =~ token_id
      assert list_output =~ "CLI Token"
      refute list_output =~ raw_token

      revoke_output =
        capture_io(fn ->
          Mix.Tasks.FinanceSmith.Mcp.Token.run(["revoke", "--id", token_id])
        end)

      assert revoke_output =~ "Revoked MCP token #{token_id}"
      assert {:error, :unauthorized} = Identity.authenticate_mcp_token(raw_token)
    end
  end

  describe "FinanceSmith.Release.McpTokens" do
    test "issues, lists, and revokes tokens without Mix" do
      alias FinanceSmith.Release.McpTokens

      user = register_user!()

      assert {:ok, %{token: token, raw_token: raw_token}} =
               McpTokens.issue(user.email, name: "Release Token", ttl_days: 7)

      assert String.starts_with?(raw_token, "fs_mcp_")
      assert {:ok, authed} = Identity.authenticate_mcp_token(raw_token)
      assert authed.id == user.id

      assert {:ok, tokens} = McpTokens.list(user.email)
      assert Enum.any?(tokens, &(&1.id == token.id and &1.name == "Release Token"))

      assert {:ok, revoked} = McpTokens.revoke(token.id)
      assert %DateTime{} = revoked.revoked_at
      assert {:error, :unauthorized} = Identity.authenticate_mcp_token(raw_token)

      assert {:error, {:user_not_found, "missing@example.com"}} =
               McpTokens.issue("missing@example.com")

      assert {:error, {:invalid_option, _}} =
               McpTokens.issue(user.email, ttl_days: 7, no_expiry: true)
    end
  end
end
