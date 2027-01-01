defmodule FinanceSmith.Release.McpTokens do
  @moduledoc """
  Release-safe runtime helper for managing database-backed, SHA-256 hashed
  MCP Personal Access Tokens (`core.mcp_api_tokens`) without `Mix` or starting
  `Endpoint`, `Oban`, or `B2.AuthServer`.

  Intended for both `Mix.Tasks.FinanceSmith.Mcp.Token` and compiled `:prod`
  releases via `bin/finance_smith eval`:

      bin/finance_smith eval 'FinanceSmith.Release.McpTokens.issue!("you@example.com")'
      bin/finance_smith eval 'FinanceSmith.Release.McpTokens.list!("you@example.com")'
      bin/finance_smith eval 'FinanceSmith.Release.McpTokens.revoke!("<token-uuid>")'
  """

  alias FinanceSmith.Identity
  alias FinanceSmith.Identity.{McpApiToken, User}

  require Ash.Query

  @default_name "Local MCP Client"
  @default_ttl_days 90

  @doc """
  Issues a new MCP token for `email`.

  Options:
    * `:name` - display label (default `"Local MCP Client"`)
    * `:ttl_days` - positive integer expiration window (default `90`)
    * `:no_expiry` - when `true`, creates a token with `expires_at: nil`
  """
  @spec issue(String.t(), keyword()) ::
          {:ok, %{token: McpApiToken.t(), raw_token: String.t()}} | {:error, term()}
  def issue(email, opts \\ []) when is_binary(email) and is_list(opts) do
    name = Keyword.get(opts, :name, @default_name)

    with {:ok, expires_at} <- resolve_expires_at(opts) do
      with_repo(fn ->
        with {:ok, %User{} = user} <- find_user_by_email(email),
             # System operator command issuing a PAT for the specified user.
             {:ok, token} <-
               Identity.issue_mcp_api_token(
                 %{name: name, expires_at: expires_at, user_id: user.id},
                 authorize?: false
               ) do
          {:ok, %{token: token, raw_token: token.__metadata__.raw_token}}
        end
      end)
    end
  end

  @doc """
  Issues a token and prints the one-time secret banner to stdout.
  """
  @spec issue!(String.t(), keyword()) :: :ok
  def issue!(email, opts \\ []) do
    case issue(email, opts) do
      {:ok, %{token: token, raw_token: raw_token}} ->
        IO.puts(format_issued_token(token, raw_token))
        :ok

      {:error, reason} ->
        raise format_error("issue MCP token", reason)
    end
  end

  @doc """
  Lists all MCP tokens belonging to `email`, newest first.
  """
  @spec list(String.t()) :: {:ok, [McpApiToken.t()]} | {:error, term()}
  def list(email) when is_binary(email) do
    with_repo(fn ->
      with {:ok, %User{} = user} <- find_user_by_email(email) do
        # System operator command listing PAT metadata (never raw secrets).
        McpApiToken
        |> Ash.Query.filter(user_id == ^user.id)
        |> Ash.Query.sort(inserted_at: :desc)
        |> Ash.read(authorize?: false)
      end
    end)
  end

  @doc """
  Lists all MCP tokens for `email` to stdout.
  """
  @spec list!(String.t()) :: :ok
  def list!(email) do
    case list(email) do
      {:ok, tokens} ->
        IO.puts(format_token_list(email, tokens))
        :ok

      {:error, reason} ->
        raise format_error("list MCP tokens", reason)
    end
  end

  @doc """
  Revokes the MCP token identified by `token_id`.
  """
  @spec revoke(String.t()) :: {:ok, McpApiToken.t()} | {:error, term()}
  def revoke(token_id) when is_binary(token_id) do
    with_repo(fn ->
      # System operator command revoking a PAT by UUID.
      with {:ok, %McpApiToken{} = token} <-
             Identity.get_mcp_api_token_by_id(token_id, authorize?: false) do
        Identity.revoke_mcp_api_token(token, authorize?: false)
      end
    end)
  end

  @doc """
  Revokes `token_id` and prints confirmation to stdout.
  """
  @spec revoke!(String.t()) :: :ok
  def revoke!(token_id) do
    case revoke(token_id) do
      {:ok, revoked} ->
        IO.puts(format_revoked_token(revoked))
        :ok

      {:error, reason} ->
        raise format_error("revoke MCP token #{token_id}", reason)
    end
  end

  @doc false
  @spec format_issued_token(McpApiToken.t(), String.t()) :: String.t()
  def format_issued_token(%McpApiToken{} = token, raw_token) when is_binary(raw_token) do
    """
    MCP token issued. Save it now — it will not be shown again.

      id:          #{token.id}
      name:        #{token.name}
      prefix:      #{token.token_prefix}
      expires_at:  #{format_datetime(token.expires_at)}
      token:       #{raw_token}

    Example Authorization header:
      Authorization: Bearer #{raw_token}
    """
  end

  @doc false
  @spec format_token_list(String.t(), [McpApiToken.t()]) :: String.t()
  def format_token_list(email, []), do: "No MCP tokens found for #{email}."

  def format_token_list(_email, records) do
    Enum.map_join(records, "\n", fn token ->
      "#{token.id} | #{token.token_prefix} | #{token.name} | " <>
        "expires=#{format_datetime(token.expires_at)} | " <>
        "last_used=#{format_datetime(token.last_used_at)} | " <>
        "revoked=#{format_datetime(token.revoked_at)}"
    end)
  end

  @doc false
  @spec format_revoked_token(McpApiToken.t()) :: String.t()
  def format_revoked_token(%McpApiToken{} = revoked) do
    "Revoked MCP token #{revoked.id} (#{revoked.token_prefix}) at #{format_datetime(revoked.revoked_at)}."
  end

  @doc false
  @spec format_error(String.t(), term()) :: String.t()
  def format_error(_action, {:user_not_found, email}), do: "No user found for email #{email}"
  def format_error(_action, {:invalid_option, message}), do: message

  def format_error(action, error) when is_exception(error) do
    "Failed to #{action}: #{Exception.message(error)}"
  end

  def format_error(action, error), do: "Failed to #{action}: #{inspect(error)}"

  defp with_repo(fun) when is_function(fun, 0) do
    _ = Application.load(:finance_smith)
    {:ok, _} = Application.ensure_all_started(:ash_postgres)

    case Ecto.Migrator.with_repo(FinanceSmith.Repo, fn _repo -> fun.() end) do
      {:ok, result, _started} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp find_user_by_email(email) do
    # System lookup selecting only non-sensitive identity columns (excludes cloaked MFA fields).
    case User
         |> Ash.Query.select([:id, :email])
         |> Ash.Query.filter(email == ^email)
         |> Ash.Query.limit(1)
         |> Ash.read_one(authorize?: false) do
      {:ok, %User{} = user} -> {:ok, user}
      {:ok, nil} -> {:error, {:user_not_found, email}}
      {:error, error} -> {:error, error}
    end
  end

  defp resolve_expires_at(opts) do
    no_expiry? = Keyword.get(opts, :no_expiry, false)
    ttl_days = Keyword.get(opts, :ttl_days)

    cond do
      no_expiry? and not is_nil(ttl_days) ->
        {:error, {:invalid_option, "Specify either --ttl-days or --no-expiry, not both."}}

      no_expiry? ->
        {:ok, nil}

      is_integer(ttl_days) and ttl_days > 0 ->
        {:ok, DateTime.utc_now() |> DateTime.add(ttl_days, :day)}

      not is_nil(ttl_days) ->
        {:error, {:invalid_option, "--ttl-days must be a positive integer."}}

      true ->
        {:ok, DateTime.utc_now() |> DateTime.add(@default_ttl_days, :day)}
    end
  end

  defp format_datetime(nil), do: "never"
  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
