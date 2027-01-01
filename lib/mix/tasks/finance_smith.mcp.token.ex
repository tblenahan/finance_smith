defmodule Mix.Tasks.FinanceSmith.Mcp.Token do
  @shortdoc "Issue, list, or revoke Finance Smith MCP Personal Access Tokens"

  @moduledoc """
  Manage database-backed, SHA-256 hashed MCP Bearer tokens (`core.mcp_api_tokens`).

  Delegates all runtime operations to `FinanceSmith.Release.McpTokens` using
  `Ecto.Migrator.with_repo/2` so it runs cleanly alongside `mix phx.server`
  without starting `Endpoint`, `Oban`, or `B2.AuthServer`.

  ## Commands

      mix finance_smith.mcp.token issue --email you@example.com [--name "Local MCP Client"] [--ttl-days 90 | --no-expiry]
      mix finance_smith.mcp.token list --email you@example.com
      mix finance_smith.mcp.token revoke --id <token-uuid>
  """

  use Mix.Task

  alias FinanceSmith.Release.McpTokens

  @impl Mix.Task
  def run(args) do
    unless Application.started_applications() |> List.keymember?(:finance_smith, 0) do
      Mix.Task.run("app.config")
    end

    case args do
      ["issue" | rest] -> run_issue(rest)
      ["list" | rest] -> run_list(rest)
      ["revoke" | rest] -> run_revoke(rest)
      _other -> Mix.raise("Usage: mix finance_smith.mcp.token <issue|list|revoke> [options]")
    end
  end

  defp run_issue(args) do
    {opts, _rest, invalid} =
      OptionParser.parse(args,
        strict: [email: :string, name: :string, ttl_days: :integer, no_expiry: :boolean]
      )

    ensure_valid_opts!(invalid)
    email = require_opt!(opts, :email)
    token_opts = Keyword.take(opts, [:name, :ttl_days, :no_expiry])

    case McpTokens.issue(email, token_opts) do
      {:ok, %{token: token, raw_token: raw_token}} ->
        Mix.shell().info(McpTokens.format_issued_token(token, raw_token))

      {:error, reason} ->
        Mix.raise(McpTokens.format_error("issue MCP token", reason))
    end
  end

  defp run_list(args) do
    {opts, _rest, invalid} = OptionParser.parse(args, strict: [email: :string])
    ensure_valid_opts!(invalid)
    email = require_opt!(opts, :email)

    case McpTokens.list(email) do
      {:ok, tokens} ->
        Mix.shell().info(McpTokens.format_token_list(email, tokens))

      {:error, reason} ->
        Mix.raise(McpTokens.format_error("list MCP tokens", reason))
    end
  end

  defp run_revoke(args) do
    {opts, _rest, invalid} = OptionParser.parse(args, strict: [id: :string])
    ensure_valid_opts!(invalid)
    token_id = require_opt!(opts, :id)

    case McpTokens.revoke(token_id) do
      {:ok, revoked} ->
        Mix.shell().info(McpTokens.format_revoked_token(revoked))

      {:error, reason} ->
        Mix.raise(McpTokens.format_error("revoke MCP token #{token_id}", reason))
    end
  end

  defp ensure_valid_opts!([]), do: :ok

  defp ensure_valid_opts!(invalid) do
    Mix.raise("Invalid option(s): #{inspect(invalid)}")
  end

  defp require_opt!(opts, key) do
    case Keyword.get(opts, key) do
      val when is_binary(val) and byte_size(val) > 0 -> val
      _ -> Mix.raise("Missing required option --#{key}")
    end
  end
end
