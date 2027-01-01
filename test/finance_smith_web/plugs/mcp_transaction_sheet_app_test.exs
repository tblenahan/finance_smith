defmodule FinanceSmithWeb.Plugs.McpTransactionSheetAppTest do
  use FinanceSmithWeb.ConnCase, async: false

  alias FinanceSmith.BankingFixtures
  alias FinanceSmith.Identity
  alias FinanceSmith.Identity.User

  @ui_uri "ui://finance-smith/transaction-sheet.html"
  @ui_mime "text/html;profile=mcp-app"

  defp unique_email, do: "mcp-app-#{System.unique_integer([:positive])}@example.com"

  defp register_user! do
    Identity.register!(unique_email(), "ValidPassword1!", authorize?: false)
  end

  defp share_household!(owner, peer) do
    peer
    |> Ash.Changeset.for_update(:update, %{})
    |> Ash.Changeset.force_change_attribute(:household_id, owner.household_id)
    |> Ash.update!(authorize?: false)

    Ash.get!(User, peer.id, authorize?: false)
  end

  defp issue_raw_token!(user, attrs \\ %{}) do
    {:ok, token} =
      Identity.issue_mcp_api_token(Map.merge(%{name: "MCP Test"}, attrs), actor: user)

    {token, token.__metadata__.raw_token}
  end

  defp mcp_post(conn, payload, raw_token, session_id \\ nil) do
    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("accept", "application/json, text/event-stream")

    conn =
      if raw_token do
        put_req_header(conn, "authorization", "Bearer #{raw_token}")
      else
        conn
      end

    conn =
      if session_id do
        put_req_header(conn, "mcp-session-id", session_id)
      else
        conn
      end

    body = if is_binary(payload), do: payload, else: Jason.encode!(payload)
    post(conn, "/mcp", body)
  end

  defp init_payload do
    %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "initialize",
      "params" => %{
        "protocolVersion" => "2025-11-25",
        "clientInfo" => %{"name" => "mcp-app-test", "version" => "0.1.0"},
        "capabilities" => %{
          "extensions" => %{
            "io.modelcontextprotocol/ui" => %{"mimeTypes" => [@ui_mime]}
          }
        }
      }
    }
  end

  defp initialize_session!(raw_token) do
    conn = mcp_post(build_conn(), init_payload(), raw_token)
    body = json_response(conn, 200)
    [session_id] = get_resp_header(conn, "mcp-session-id")
    {session_id, body}
  end

  describe "authentication, loopback gate, and body limits" do
    test "returns 401 with www-authenticate for missing, malformed, expired, revoked, and locked-user tokens" do
      user = register_user!()

      past = DateTime.utc_now() |> DateTime.add(-120, :second)
      {_exp_token, expired_raw} = issue_raw_token!(user, %{name: "Expired", expires_at: past})

      {rev_token, revoked_raw} = issue_raw_token!(user, %{name: "Revoked"})
      {:ok, _} = Identity.revoke_mcp_api_token(rev_token, actor: user)

      locked_user = register_user!()
      {_lock_token, locked_raw} = issue_raw_token!(locked_user, %{name: "Locked"})

      locked_user
      |> Ash.Changeset.for_update(:update, %{})
      |> Ash.Changeset.force_change_attribute(
        :locked_until,
        DateTime.utc_now() |> DateTime.add(300, :second)
      )
      |> Ash.update!(authorize?: false)

      unauthed_tokens = [
        nil,
        "bad-token",
        expired_raw,
        revoked_raw,
        locked_raw
      ]

      rpc_requests = [
        init_payload(),
        %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list", "params" => %{}},
        %{
          "jsonrpc" => "2.0",
          "id" => 3,
          "method" => "resources/read",
          "params" => %{"uri" => @ui_uri}
        },
        %{
          "jsonrpc" => "2.0",
          "id" => 4,
          "method" => "tools/call",
          "params" => %{
            "name" => "fetch_transaction_sheet_rows",
            "arguments" => %{"input" => %{}}
          }
        }
      ]

      for token <- unauthed_tokens, req <- rpc_requests do
        conn = mcp_post(build_conn(), req, token)
        assert conn.status == 401
        assert ["Bearer realm=\"finance-smith-mcp\""] = get_resp_header(conn, "www-authenticate")
        assert ["no-store"] = get_resp_header(conn, "cache-control")
      end
    end

    test "enforces loopback-only access when :mcp_enforce_loopback is enabled unless MCP_ALLOW_REMOTE=true" do
      user = register_user!()
      {_token, raw_token} = issue_raw_token!(user)

      prev_cfg = Application.get_env(:finance_smith, :mcp_enforce_loopback)
      prev_env = System.get_env("MCP_ALLOW_REMOTE")
      Application.put_env(:finance_smith, :mcp_enforce_loopback, true)
      System.delete_env("MCP_ALLOW_REMOTE")

      on_exit(fn ->
        if is_nil(prev_cfg) do
          Application.delete_env(:finance_smith, :mcp_enforce_loopback)
        else
          Application.put_env(:finance_smith, :mcp_enforce_loopback, prev_cfg)
        end

        if is_nil(prev_env) do
          System.delete_env("MCP_ALLOW_REMOTE")
        else
          System.put_env("MCP_ALLOW_REMOTE", prev_env)
        end
      end)

      # Non-loopback remote_ip blocked with 403
      remote_conn =
        %{build_conn() | remote_ip: {203, 0, 113, 10}}
        |> mcp_post(init_payload(), raw_token)

      assert remote_conn.status == 403

      # Loopback with any forwarding header is blocked with 403
      for header <-
            ~w(cf-connecting-ip x-forwarded-for forwarded x-real-ip x-client-ip x-forwarded-proto x-forwarded-host) do
        forwarded_conn =
          %{build_conn() | remote_ip: {127, 0, 0, 1}}
          |> put_req_header(header, "203.0.113.10")
          |> mcp_post(init_payload(), raw_token)

        assert forwarded_conn.status == 403, "expected 403 when #{header} is present"
      end

      # IPv4-mapped IPv6 loopback passes; non-loopback mapped IPv6 is blocked
      mapped_loopback_conn =
        %{build_conn() | remote_ip: {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}}
        |> mcp_post(init_payload(), raw_token)

      assert mapped_loopback_conn.status == 200

      mapped_remote_conn =
        %{build_conn() | remote_ip: {0, 0, 0, 0, 0, 0xFFFF, 0xCB00, 0x710A}}
        |> mcp_post(init_payload(), raw_token)

      assert mapped_remote_conn.status == 403

      # Clean loopback passes
      local_conn =
        %{build_conn() | remote_ip: {127, 0, 0, 1}}
        |> mcp_post(init_payload(), raw_token)

      assert local_conn.status == 200

      # Explicit MCP_ALLOW_REMOTE=true permits forwarded remote call with valid Bearer token
      System.put_env("MCP_ALLOW_REMOTE", "true")

      allowed_conn =
        %{build_conn() | remote_ip: {203, 0, 113, 10}}
        |> put_req_header("x-forwarded-for", "203.0.113.10")
        |> mcp_post(init_payload(), raw_token)

      assert allowed_conn.status == 200
    end

    test "returns 413 for payloads > 64KB on POST/DELETE, 415 on non-JSON, 405 on GET/DELETE, and -32700 on malformed JSON" do
      user = register_user!()
      {_token, raw_token} = issue_raw_token!(user)

      # GET without token is 401; with token is 405 Allow: POST
      get_unauthed = get(build_conn(), "/mcp")
      assert get_unauthed.status == 401

      get_authed =
        build_conn()
        |> put_req_header("authorization", "Bearer #{raw_token}")
        |> get("/mcp")

      assert get_authed.status == 405
      assert get_resp_header(get_authed, "allow") == ["POST"]

      # DELETE empty body is 405; DELETE > 64KB JSON body is 413
      delete_authed =
        build_conn()
        |> put_req_header("authorization", "Bearer #{raw_token}")
        |> delete("/mcp")

      assert delete_authed.status == 405

      oversized = ~s({"pad":"#{String.duplicate("a", 70_000)}"})

      delete_too_large =
        build_conn()
        |> put_req_header("authorization", "Bearer #{raw_token}")
        |> put_req_header("content-type", "application/json")
        |> delete("/mcp", oversized)

      assert delete_too_large.status == 413

      too_large_conn = mcp_post(build_conn(), oversized, raw_token)
      assert too_large_conn.status == 413

      # Non-JSON POST returns 415 JSON-RPC -32600
      non_json_conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{raw_token}")
        |> put_req_header("content-type", "text/plain")
        |> post("/mcp", "hello")

      non_json_body = json_response(non_json_conn, 415)
      assert non_json_body["error"]["code"] == -32_600

      bad_json_conn = mcp_post(build_conn(), "{not json", raw_token)
      body = json_response(bad_json_conn, 400)
      assert body["error"]["code"] == -32_700
    end
  end

  describe "MCP Apps discovery, resource read, and actor propagation" do
    test "advertises io.modelcontextprotocol/ui, lists exact 5 tools with _meta, and serves transaction_sheet.html" do
      user = register_user!()
      {_token, raw_token} = issue_raw_token!(user)

      {session_id, init_body} = initialize_session!(raw_token)

      assert get_in(init_body, [
               "result",
               "capabilities",
               "extensions",
               "io.modelcontextprotocol/ui"
             ]) == %{"mimeTypes" => [@ui_mime]}

      list_conn =
        mcp_post(
          build_conn(),
          %{"jsonrpc" => "2.0", "id" => 2, "method" => "tools/list", "params" => %{}},
          raw_token,
          session_id
        )

      tools = json_response(list_conn, 200)["result"]["tools"]
      by_name = Map.new(tools, &{&1["name"], &1})

      assert MapSet.new(Map.keys(by_name)) ==
               MapSet.new([
                 "query_transactions",
                 "fetch_transaction_sheet_rows",
                 "get_workspace_context",
                 "list_saved_views",
                 "upsert_saved_view"
               ])

      assert by_name["query_transactions"]["_meta"] == %{"ui" => %{"resourceUri" => @ui_uri}}

      assert by_name["fetch_transaction_sheet_rows"]["_meta"] == %{
               "ui" => %{"visibility" => ["app"]}
             }

      res_conn =
        mcp_post(
          build_conn(),
          %{
            "jsonrpc" => "2.0",
            "id" => 3,
            "method" => "resources/read",
            "params" => %{"uri" => @ui_uri}
          },
          raw_token,
          session_id
        )

      assert [content] = json_response(res_conn, 200)["result"]["contents"]
      assert content["uri"] == @ui_uri
      assert content["mimeType"] == @ui_mime
      assert get_in(content, ["_meta", "ui", "permissions", "clipboardWrite"]) == %{}
      assert content["text"] =~ "fetch_transaction_sheet_rows"
      assert content["text"] =~ "2026-01-26"
      assert content["text"] =~ "Copy TSV"
      # Verify zero vh or height: 100% rules to prevent resize loops
      refute Regex.match?(~r/\d+vh\b/, content["text"])
      refute content["text"] =~ "height: 100%"
    end

    test "propagates Bearer token actor end-to-end across query_transactions and fetch_transaction_sheet_rows with strict household isolation" do
      user_a = register_user!()
      peer_a2 = share_household!(user_a, register_user!())
      stranger_b = register_user!()

      {_ta, token_a} = issue_raw_token!(user_a, %{name: "User A"})
      {_tb, token_b} = issue_raw_token!(stranger_b, %{name: "Stranger B"})

      acc_a =
        BankingFixtures.create_account!(BankingFixtures.create_plaid_item!(user_a), %{
          name: "A Checking"
        })

      acc_a2 =
        BankingFixtures.create_account!(BankingFixtures.create_plaid_item!(peer_a2), %{
          name: "A2 Card"
        })

      acc_b =
        BankingFixtures.create_account!(BankingFixtures.create_plaid_item!(stranger_b), %{
          name: "B Secret Vault"
        })

      BankingFixtures.create_transaction!(acc_a, %{amount: 3500, merchant_name: "Alpha Coffee"})
      BankingFixtures.create_transaction!(acc_a2, %{amount: 1500, merchant_name: "Peer Bakery"})

      BankingFixtures.create_transaction!(acc_b, %{
        amount: 99_900,
        merchant_name: "Stranger Yacht"
      })

      {session_a, _} = initialize_session!(token_a)
      {session_b, _} = initialize_session!(token_b)

      # User A household scope sees A + A2 (never B)
      qa_hh =
        mcp_post(
          build_conn(),
          %{
            "jsonrpc" => "2.0",
            "id" => 10,
            "method" => "tools/call",
            "params" => %{
              "name" => "query_transactions",
              "arguments" => %{"input" => %{"scope" => "household"}}
            }
          },
          token_a,
          session_a
        )

      qa_res = json_response(qa_hh, 200)["result"]["structuredContent"]
      assert qa_res["total_count"] == 2
      assert qa_res["total_amount_sum"] == "50.00"
      assert qa_res["summary"] =~ "OUTFLOW/SPEND"

      fa_hh =
        mcp_post(
          build_conn(),
          %{
            "jsonrpc" => "2.0",
            "id" => 11,
            "method" => "tools/call",
            "params" => %{
              "name" => "fetch_transaction_sheet_rows",
              "arguments" => %{
                "input" =>
                  Map.merge(qa_res["filters"], %{
                    "scope" => "household",
                    "page" => 1,
                    "page_size" => 50
                  })
              }
            }
          },
          token_a,
          session_a
        )

      fa_res = json_response(fa_hh, 200)["result"]["structuredContent"]
      assert fa_res["total_count"] == 2
      assert fa_res["total_amount_sum"] == "50.00"

      assert MapSet.new(fa_res["rows"], & &1["merchant_name"]) ==
               MapSet.new(["Alpha Coffee", "Peer Bakery"])

      # User A personal scope sees only A
      fa_personal =
        mcp_post(
          build_conn(),
          %{
            "jsonrpc" => "2.0",
            "id" => 12,
            "method" => "tools/call",
            "params" => %{
              "name" => "fetch_transaction_sheet_rows",
              "arguments" => %{
                "input" => %{"scope" => "personal", "page" => 1, "page_size" => 50}
              }
            }
          },
          token_a,
          session_a
        )

      fa_p_res = json_response(fa_personal, 200)["result"]["structuredContent"]
      assert fa_p_res["total_count"] == 1
      assert fa_p_res["total_amount_sum"] == "35.00"
      assert Enum.map(fa_p_res["rows"], & &1["merchant_name"]) == ["Alpha Coffee"]

      # Stranger B sees only B (zero leakage of Household A rows or totals)
      fb =
        mcp_post(
          build_conn(),
          %{
            "jsonrpc" => "2.0",
            "id" => 13,
            "method" => "tools/call",
            "params" => %{
              "name" => "fetch_transaction_sheet_rows",
              "arguments" => %{
                "input" => %{"scope" => "household", "page" => 1, "page_size" => 50}
              }
            }
          },
          token_b,
          session_b
        )

      fb_res = json_response(fb, 200)["result"]["structuredContent"]
      assert fb_res["total_count"] == 1
      assert fb_res["total_amount_sum"] == "999.00"
      assert Enum.map(fb_res["rows"], & &1["merchant_name"]) == ["Stranger Yacht"]
    end

    test "origin_allowed?/1 and POST /mcp permit loopback and https://<PHX_HOST> only" do
      user = register_user!()
      {_token, raw_token} = issue_raw_token!(user)

      prev_host = System.get_env("PHX_HOST")
      System.put_env("PHX_HOST", "smith.example.test")

      on_exit(fn ->
        if is_nil(prev_host),
          do: System.delete_env("PHX_HOST"),
          else: System.put_env("PHX_HOST", prev_host)
      end)

      assert FinanceSmithWeb.Plugs.McpEndpoint.origin_allowed?("http://localhost:4000")
      assert FinanceSmithWeb.Plugs.McpEndpoint.origin_allowed?("http://127.0.0.1:4000")
      assert FinanceSmithWeb.Plugs.McpEndpoint.origin_allowed?("https://smith.example.test")
      refute FinanceSmithWeb.Plugs.McpEndpoint.origin_allowed?("http://smith.example.test")
      refute FinanceSmithWeb.Plugs.McpEndpoint.origin_allowed?("https://evil.example.com")

      for bad_origin <- ["https://evil.example.com", "http://smith.example.test"] do
        conn =
          build_conn()
          |> put_req_header("origin", bad_origin)
          |> mcp_post(init_payload(), raw_token)

        body = json_response(conn, 403)
        assert body["error"]["code"] == -32_600
      end

      for ok_origin <- ["http://localhost:4000", "https://smith.example.test"] do
        conn =
          build_conn()
          |> put_req_header("origin", ok_origin)
          |> mcp_post(init_payload(), raw_token)

        assert conn.status == 200
      end
    end
  end
end
