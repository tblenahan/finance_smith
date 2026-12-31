defmodule FinanceSmith.Identity.McpApiToken do
  @moduledoc """
  Database-backed, revocable Personal Access Tokens for `/mcp` Bearer authentication.

  Only the non-secret 12-character `token_prefix` and lower-hex SHA-256 `token_hash`
  are persisted in PostgreSQL. Raw `fs_mcp_...` tokens are generated with 256 bits
  of CSPRNG entropy and returned once via `record.__metadata__.raw_token`.
  """

  use Ash.Resource,
    domain: FinanceSmith.Identity,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @token_prefix "fs_mcp_"

  postgres do
    table "mcp_api_tokens"
    repo FinanceSmith.Repo
    schema "core"

    references do
      reference :user, on_delete: :delete, index?: true
    end
  end

  actions do
    defaults [:read, :destroy]

    read :by_token_hash do
      argument :token_hash, :string do
        allow_nil? false
        sensitive? true
      end

      get? true
      prepare build(load: [:user])
      filter expr(token_hash == ^arg(:token_hash))
    end

    create :issue do
      accept [:name, :expires_at]

      argument :user_id, :uuid do
        allow_nil? true
      end

      change &__MODULE__.prepare_issued_token/2
    end

    update :revoke do
      accept []
      require_atomic? false

      change fn changeset, _context ->
        if is_nil(changeset.data.revoked_at) do
          Ash.Changeset.force_change_attribute(changeset, :revoked_at, DateTime.utc_now())
        else
          changeset
        end
      end
    end

    update :touch_last_used do
      accept []
      require_atomic? false
      change set_attribute(:last_used_at, &DateTime.utc_now/0)
    end
  end

  policies do
    policy action(:issue) do
      authorize_if FinanceSmith.Checks.AuthenticatedHouseholdActor
    end

    policy action_type(:read) do
      authorize_if expr(user_id == ^actor(:id))
    end

    policy action([:revoke, :destroy]) do
      authorize_if expr(user_id == ^actor(:id))
    end

    # System-only update invoked strictly via authorize?: false during Bearer auth resolution.
    policy action(:touch_last_used) do
      forbid_if always()
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints trim?: true, min_length: 1, max_length: 100
    end

    attribute :token_prefix, :string do
      allow_nil? false
      public? true
    end

    attribute :token_hash, :string do
      allow_nil? false
      sensitive? true
    end

    attribute :expires_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :revoked_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :last_used_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :user, FinanceSmith.Identity.User do
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_token_hash, [:token_hash]
  end

  @doc """
  Generates a 256-bit CSPRNG MCP Bearer token prefixed with `fs_mcp_`.
  """
  @spec generate_raw_token() :: String.t()
  def generate_raw_token do
    @token_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
  end

  @doc """
  Computes the lower-hex SHA-256 digest stored in `token_hash`.
  """
  @spec hash_raw_token(String.t()) :: String.t()
  def hash_raw_token(raw_token) when is_binary(raw_token) do
    :crypto.hash(:sha256, raw_token)
    |> Base.encode16(case: :lower)
  end

  @doc """
  Returns the non-secret 12-character display prefix for operator listings.
  """
  @spec extract_prefix(String.t()) :: String.t()
  def extract_prefix(raw_token) when is_binary(raw_token) do
    String.slice(raw_token, 0, 12)
  end

  @doc false
  def prepare_issued_token(changeset, context) do
    case resolve_target_user_id(changeset, context.actor) do
      {:ok, user_id} ->
        raw_token = generate_raw_token()

        changeset
        |> Ash.Changeset.force_change_attribute(:user_id, user_id)
        |> Ash.Changeset.force_change_attribute(:token_prefix, extract_prefix(raw_token))
        |> Ash.Changeset.force_change_attribute(:token_hash, hash_raw_token(raw_token))
        |> Ash.Changeset.after_action(fn _cs, record ->
          {:ok, Ash.Resource.put_metadata(record, :raw_token, raw_token)}
        end)

      {:error, message} ->
        Ash.Changeset.add_error(changeset, field: :user_id, message: message)
    end
  end

  # When an actor is present, always bind issuance to the actor's own ID so
  # callers can never mint tokens on behalf of another user.
  defp resolve_target_user_id(_changeset, %{id: actor_id})
       when is_binary(actor_id) and byte_size(actor_id) > 0 do
    {:ok, actor_id}
  end

  defp resolve_target_user_id(changeset, _actor) do
    case Ash.Changeset.get_argument(changeset, :user_id) do
      user_id when is_binary(user_id) and byte_size(user_id) > 0 ->
        {:ok, user_id}

      _missing ->
        {:error, "is required when issuing without an actor"}
    end
  end
end
