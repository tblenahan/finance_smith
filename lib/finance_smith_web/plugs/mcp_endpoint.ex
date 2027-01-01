defmodule FinanceSmithWeb.Plugs.McpEndpoint do
  @moduledoc """
  Authenticated Streamable HTTP transport plug for `/mcp`.

  Enforces:
  1. Loopback-only access in `:prod` unless `MCP_ALLOW_REMOTE=true` (rejecting
     non-loopback `remote_ip` and proxy-forwarded requests with HTTP 403).
  2. Database-backed SHA-256 hashed Bearer token auth (`McpApiToken`) before
     reading any request body bytes (HTTP 401 on missing/invalid/revoked/expired).
  3. A 64 KB JSON request body limit (HTTP 413 on oversize, JSON-RPC `-32700`
     on malformed JSON) prior to forwarding to `AshAi.Mcp.Router`.
  4. Origin validation permitting loopback origins plus `https://<PHX_HOST>`
     when `PHX_HOST` is configured.
  """

  @behaviour Plug

  import Plug.Conn

  alias AshAi.Mcp.{Router, Server}
  alias FinanceSmith.Identity

  @default_enforce_loopback Mix.env() == :prod
  @loopback_hosts ["localhost", "127.0.0.1", "::1", "[::1]"]
  @bearer_regex ~r/\ABearer\s+(\S+)\z/i

  @unauthorized_body ~s({"error":"unauthorized","message":"Valid Bearer token required."})
  @forbidden_body ~s({"error":"forbidden","message":"Remote MCP access is disabled."})

  @parsers_opts Plug.Parsers.init(
                  parsers: [:json],
                  pass: ["application/json"],
                  json_decoder: Jason,
                  length: 65_536
                )

  @mcp_router_opts Router.init(
                     tools: [
                       :query_transactions,
                       :fetch_transaction_sheet_rows,
                       :get_workspace_context,
                       :list_saved_views,
                       :upsert_saved_view
                     ],
                     mcp_resources: [:transaction_sheet],
                     allowed_origins: &__MODULE__.origin_allowed?/1,
                     otp_app: :finance_smith
                   )

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{path_info: ["mcp" | rest]} = conn, _opts) do
    with :ok <- check_loopback_access(conn),
         {:ok, user} <- authenticate_bearer(conn),
         {:ok, conn} <- parse_bounded_json(conn) do
      conn
      |> Ash.PlugHelpers.set_actor(user)
      |> Plug.forward(rest, Router, @mcp_router_opts)
      |> halt()
    else
      {:error, :forbidden} ->
        send_forbidden(conn)

      {:error, :unauthorized} ->
        send_unauthorized(conn)

      {:halted, conn} ->
        conn
    end
  end

  def call(conn, _opts), do: conn

  @doc """
  Origin allowlist predicate passed to `AshAi.Mcp.Router`.

  Allows localhost/loopback origins and `https://<PHX_HOST>` when configured.
  """
  @spec origin_allowed?(term()) :: boolean()
  def origin_allowed?(origin) when is_binary(origin) do
    host = URI.parse(origin).host

    cond do
      host in @loopback_hosts ->
        true

      phx_host = configured_phx_host() ->
        origin == "https://#{phx_host}"

      true ->
        false
    end
  end

  def origin_allowed?(_origin), do: false

  defp check_loopback_access(conn) do
    enforce? =
      Application.get_env(:finance_smith, :mcp_enforce_loopback, @default_enforce_loopback)

    if enforce? and System.get_env("MCP_ALLOW_REMOTE") != "true" do
      if loopback_ip?(conn.remote_ip) and not forwarded_headers_present?(conn) do
        :ok
      else
        {:error, :forbidden}
      end
    else
      :ok
    end
  end

  @forwarded_headers ~w(
    cf-connecting-ip
    x-forwarded-for
    forwarded
    x-real-ip
    x-client-ip
    x-forwarded-proto
    x-forwarded-host
  )

  defp loopback_ip?({127, _, _, _}), do: true
  defp loopback_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback_ip?({0, 0, 0, 0, 0, 0xFFFF, hi, _lo}) when hi in 0x7F00..0x7FFF, do: true
  defp loopback_ip?(_ip), do: false

  defp forwarded_headers_present?(conn) do
    Enum.any?(@forwarded_headers, fn header -> get_req_header(conn, header) != [] end)
  end

  defp authenticate_bearer(conn) do
    with [header] <- get_req_header(conn, "authorization"),
         [_full, raw_token] <- Regex.run(@bearer_regex, header),
         {:ok, user} <- Identity.authenticate_mcp_token(raw_token) do
      {:ok, user}
    else
      _ -> {:error, :unauthorized}
    end
  end

  defp parse_bounded_json(conn) do
    {:ok, Plug.Parsers.call(conn, @parsers_opts)}
  rescue
    Plug.Parsers.RequestTooLargeError ->
      conn =
        conn
        |> Server.send_error_without_id(413, -32_600, "Request payload exceeds 64KB limit")
        |> halt()

      {:halted, conn}

    Plug.Parsers.UnsupportedMediaTypeError ->
      conn =
        conn
        |> Server.send_error_without_id(415, -32_600, "Unsupported media type")
        |> halt()

      {:halted, conn}

    Plug.Parsers.ParseError ->
      conn =
        conn
        |> Server.send_error_without_id(400, -32_700, "Parse error")
        |> halt()

      {:halted, conn}
  end

  defp configured_phx_host do
    case System.get_env("PHX_HOST") do
      nil ->
        nil

      value ->
        case String.trim(value) do
          "" -> nil
          host -> host
        end
    end
  end

  defp send_unauthorized(conn) do
    conn
    |> put_resp_header("www-authenticate", ~s(Bearer realm="finance-smith-mcp"))
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(401, @unauthorized_body)
    |> halt()
  end

  defp send_forbidden(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("application/json")
    |> send_resp(403, @forbidden_body)
    |> halt()
  end
end
