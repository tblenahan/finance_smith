defmodule Mix.Tasks.FinanceSmith.Mcp.Token do
  @shortdoc "Issue, list, or revoke Finance Smith MCP Personal Access Tokens"

  @moduledoc """
  Manage database-backed, SHA-256 hashed MCP Bearer tokens (`core.mcp_api_tokens`).

  ## Commands

      mix finance_smith.mcp.token issue --email you@example.com [--name "Local MCP Client"] [--ttl-days 90 | --no-expiry]
      mix finance_smith.mcp.token list --email you@example.com
      mix finance_smith.mcp.token revoke --id <token-uuid>
  """

  use Mix.Task

  alias FinanceSmith.Identity
  alias FinanceSmith.Identity.{McpApiToken, User}

  require Ash.Query

  @default_name "Local MCP Client"
  @default_ttl_days 90

  @impl Mix.Task
  def run(args) do
    unless Application.started_applications() |> List.keymember?(:finance_smith, 0) do
      Mix.Task.run("app.start")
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
    name = Keyword.get(opts, :name, @default_name)
    expires_at = resolve_expires_at!(opts)

    with {:ok, %User{} = user} <- find_user_by_email(email),
         # System CLI task executed by the host operator.
         {:ok, token} <-
           Identity.issue_mcp_api_token(
             %{name: name, expires_at: expires_at, user_id: user.id},
             authorize?: false
           ) do
      raw_token = token.__metadata__.raw_token

      Mix.shell().info("""
      MCP token issued. Save it now — it will not be shown again.

        id:          #{token.id}
        name:        #{token.name}
        prefix:      #{token.token_prefix}
        expires_at:  #{format_datetime(token.expires_at)}
        token:       #{raw_token}

      Example Authorization header:
        Authorization: Bearer #{raw_token}
      """)
    else
      {:error, :user_not_found} ->
        Mix.raise("No user found for email #{email}")

      {:error, error} ->
        Mix.raise("Failed to issue MCP token: #{Exception.message(error)}")
    end
  end

  defp run_list(args) do
    {opts, _rest, invalid} = OptionParser.parse(args, strict: [email: :string])
    ensure_valid_opts!(invalid)
    email = require_opt!(opts, :email)

    with {:ok, %User{} = user} <- find_user_by_email(email),
         # System CLI task executed by the host operator.
         {:ok, tokens} <-
           McpApiToken
           |> Ash.Query.filter(user_id == ^user.id)
           |> Ash.Query.sort(inserted_at: :desc)
           |> Ash.read(authorize?: false) do
      case tokens do
        [] ->
          Mix.shell().info("No MCP tokens found for #{email}.")

        records ->
          Enum.each(records, fn token ->
            Mix.shell().info(
              "#{token.id} | #{token.token_prefix} | #{token.name} | " <>
                "expires=#{format_datetime(token.expires_at)} | " <>
                "last_used=#{format_datetime(token.last_used_at)} | " <>
                "revoked=#{format_datetime(token.revoked_at)}"
            )
          end)
      end
    else
      {:error, :user_not_found} ->
        Mix.raise("No user found for email #{email}")

      {:error, error} ->
        Mix.raise("Failed to list MCP tokens: #{Exception.message(error)}")
    end
  end

  defp run_revoke(args) do
    {opts, _rest, invalid} = OptionParser.parse(args, strict: [id: :string])
    ensure_valid_opts!(invalid)
    token_id = require_opt!(opts, :id)

    # System CLI task executed by the host operator.
    with {:ok, %McpApiToken{} = token} <-
           Identity.get_mcp_api_token_by_id(token_id, authorize?: false),
         {:ok, revoked} <- Identity.revoke_mcp_api_token(token, authorize?: false) do
      Mix.shell().info(
        "Revoked MCP token #{revoked.id} (#{revoked.token_prefix}) at #{format_datetime(revoked.revoked_at)}."
      )
    else
      {:error, error} ->
        Mix.raise("Failed to revoke MCP token #{token_id}: #{Exception.message(error)}")
    end
  end

  defp find_user_by_email(email) do
    # System CLI lookup by exact email executed by the host operator.
    case User
         |> Ash.Query.filter(email == ^email)
         |> Ash.Query.limit(1)
         |> Ash.read_one(authorize?: false) do
      {:ok, %User{} = user} -> {:ok, user}
      {:ok, nil} -> {:error, :user_not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp resolve_expires_at!(opts) do
    no_expiry? = Keyword.get(opts, :no_expiry, false)
    ttl_days = Keyword.get(opts, :ttl_days)

    cond do
      no_expiry? and not is_nil(ttl_days) ->
        Mix.raise("Specify either --ttl-days or --no-expiry, not both.")

      no_expiry? ->
        nil

      is_integer(ttl_days) and ttl_days > 0 ->
        DateTime.utc_now() |> DateTime.add(ttl_days, :day)

      not is_nil(ttl_days) ->
        Mix.raise("--ttl-days must be a positive integer.")

      true ->
        DateTime.utc_now() |> DateTime.add(@default_ttl_days, :day)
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

  defp format_datetime(nil), do: "never"
  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
