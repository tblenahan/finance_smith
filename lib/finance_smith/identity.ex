defmodule FinanceSmith.Identity do
  use Ash.Domain

  resources do
    resource FinanceSmith.Identity.Household do
      # Used by the dashboard to load household-level KPI aggregates.
      define :get_household_with_kpis, action: :read, get_by: [:id]
    end

    resource FinanceSmith.Identity.User do
      define :register, action: :register, args: [:email, :password]

      define :register_and_join,
        action: :register_and_join,
        args: [:email, :password, :existing_member_email, :existing_member_password]

      define :sign_in, action: :sign_in, args: [:email, :password]
      define :generate_mfa_secret, action: :generate_mfa_secret
      define :enable_mfa, action: :enable_mfa, args: [:code]
      define :verify_mfa_login, action: :verify_mfa_login, args: [:code]
      define :record_failed_login, action: :record_failed_login
      define :clear_auth_lockout, action: :clear_auth_lockout

      # Used by the dashboard to load user-level KPI aggregates.
      define :get_user_with_kpis, action: :read, get_by: [:id]
    end

    resource FinanceSmith.Identity.McpApiToken do
      define :issue_mcp_api_token, action: :issue
      define :list_mcp_api_tokens, action: :read
      define :get_mcp_api_token_by_id, action: :read, get_by: [:id]
      define :get_mcp_api_token_by_hash, action: :by_token_hash, args: [:token_hash]
      define :revoke_mcp_api_token, action: :revoke
      define :touch_mcp_api_token_last_used, action: :touch_last_used
    end
  end

  alias FinanceSmith.Identity.McpApiToken

  @last_used_throttle_seconds 60

  @doc """
  Verifies email and password; returns {:ok, user} or {:error, reason}.

  Enforces persistent brute-force lockout: if the user's locked_until is in
  the future, returns {:error, {:locked, remaining_seconds}}. On password
  failure, increments failed_auth_attempts and locks after 5 consecutive
  failures. On success, resets the counter.
  """
  def verify_sign_in(email, password) do
    case sign_in(email, password, authorize?: false) do
      {:ok, [user | _]} ->
        if user.locked_until && DateTime.compare(user.locked_until, DateTime.utc_now()) == :gt do
          remaining =
            DateTime.diff(user.locked_until, DateTime.utc_now(), :second) |> Kernel.max(1)

          {:error, {:locked, remaining}}
        else
          if Bcrypt.verify_pass(password, user.password_hash) do
            clear_auth_lockout(user, authorize?: false)
            {:ok, user}
          else
            record_failed_login(user, authorize?: false)
            {:error, :invalid_credentials}
          end
        end

      _ ->
        # Don't reveal whether the email exists; still constant-time.
        Bcrypt.no_user_verify()
        {:error, :invalid_credentials}
    end
  end

  @doc """
  Authenticates a raw `fs_mcp_...` Bearer token against `core.mcp_api_tokens`.

  Fast-rejects malformed values before querying PostgreSQL, compares SHA-256
  digests in constant time, rejects revoked/expired tokens and locked-out users,
  and throttles `last_used_at` updates to at most once every 60 seconds.
  """
  @spec authenticate_mcp_token(term()) ::
          {:ok, FinanceSmith.Identity.User.t()} | {:error, :unauthorized}
  def authenticate_mcp_token(raw_token)
      when is_binary(raw_token) and byte_size(raw_token) >= 40 and byte_size(raw_token) <= 128 do
    if String.starts_with?(raw_token, "fs_mcp_") do
      verify_mcp_token_digest(raw_token)
    else
      {:error, :unauthorized}
    end
  end

  def authenticate_mcp_token(_raw_token), do: {:error, :unauthorized}

  defp verify_mcp_token_digest(raw_token) do
    digest = McpApiToken.hash_raw_token(raw_token)
    now = DateTime.utc_now()

    # System auth-resolution lookup (mirrors UserAuth.fetch_current_user/2).
    case get_mcp_api_token_by_hash(digest, authorize?: false) do
      {:ok, %McpApiToken{} = token} ->
        with true <- Plug.Crypto.secure_compare(token.token_hash, digest),
             true <- is_nil(token.revoked_at),
             true <- active_timestamp?(token.expires_at, now),
             %FinanceSmith.Identity.User{} = user <- token.user,
             true <- user_not_locked?(user.locked_until, now) do
          maybe_touch_last_used(token, now)
          {:ok, user}
        else
          _ -> {:error, :unauthorized}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp active_timestamp?(nil, _now), do: true

  defp active_timestamp?(%DateTime{} = expires_at, now),
    do: DateTime.compare(expires_at, now) == :gt

  defp user_not_locked?(nil, _now), do: true

  defp user_not_locked?(%DateTime{} = locked_until, now),
    do: DateTime.compare(locked_until, now) != :gt

  defp maybe_touch_last_used(%McpApiToken{last_used_at: nil} = token, _now) do
    _ = touch_mcp_api_token_last_used(token, authorize?: false)
    :ok
  end

  defp maybe_touch_last_used(%McpApiToken{last_used_at: last_used_at} = token, now) do
    if DateTime.diff(now, last_used_at, :second) >= @last_used_throttle_seconds do
      _ = touch_mcp_api_token_last_used(token, authorize?: false)
    end

    :ok
  end
end
