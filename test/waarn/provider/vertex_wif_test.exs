defmodule Waarn.Provider.VertexWifTest do
  use ExUnit.Case, async: false

  alias Waarn.CloudAuth.GcpTokenCache
  alias Waarn.Provider.Vertex

  setup do
    orig_secrets_dir = Application.get_env(:waarn, :secrets_dir)
    orig_gcp_wif = Application.get_env(:waarn, :gcp_wif_auth, false)
    tmp_dir = Path.join(System.tmp_dir!(), "waarn-wif-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    Application.put_env(:waarn, :secrets_dir, tmp_dir)
    Application.put_env(:waarn, :gcp_wif_auth, true)
    GcpTokenCache.clear()

    on_exit(fn ->
      if orig_secrets_dir do
        Application.put_env(:waarn, :secrets_dir, orig_secrets_dir)
      else
        Application.delete_env(:waarn, :secrets_dir)
      end

      Application.put_env(:waarn, :gcp_wif_auth, orig_gcp_wif)
      GcpTokenCache.clear()
      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  test "rejects WIF and ambient ADC when WAARN_GCP_WIF_AUTH is disabled", %{tmp_dir: tmp_dir} do
    Application.put_env(:waarn, :gcp_wif_auth, false)

    wif_file = Path.join(tmp_dir, "wif-disabled.json")

    File.write!(
      wif_file,
      Jason.encode!(%{
        "type" => "external_account",
        "audience" =>
          "//iam.googleapis.com/projects/123456/locations/global/workloadIdentityPools/k8s/providers/eks",
        "subject_token_type" => "urn:ietf:params:oauth:token-type:jwt",
        "token_url" => "http://127.0.0.1:1/v1/token",
        "credential_source" => %{"file" => "/nonexistent"}
      })
    )

    wif_deployment = %{
      model_name: "gemini-wif-disabled",
      provider: :vertex,
      model: "gemini-2.5-flash",
      project_id: "test-proj",
      location: "us-central1",
      credentials_file: wif_file,
      headers: %{}
    }

    assert {:error, {:config_error, wif_msg}} =
             Vertex.chat_completion(wif_deployment, %{
               "model" => "gemini-wif-disabled",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })

    assert wif_msg =~ "WAARN_GCP_WIF_AUTH=true"

    adc_deployment = Map.delete(wif_deployment, :credentials_file)

    assert {:error, {:config_error, adc_msg}} =
             Vertex.chat_completion(adc_deployment, %{
               "model" => "gemini-wif-disabled",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })

    assert adc_msg =~ "WAARN_GCP_WIF_AUTH=true"
  end

  test "exchanges projected subject token and impersonates GCP service account via WIF", %{
    tmp_dir: tmp_dir
  } do
    sts_bypass = Bypass.open()
    iam_bypass = Bypass.open()
    vertex_bypass = Bypass.open()

    subject_token_file = Path.join(tmp_dir, "k8s-projected-token")
    File.write!(subject_token_file, "k8s-oidc-jwt-token")

    wif_file = Path.join(tmp_dir, "wif-external-account.json")

    wif_config = %{
      "type" => "external_account",
      "audience" =>
        "//iam.googleapis.com/projects/123456/locations/global/workloadIdentityPools/k8s/providers/eks",
      "subject_token_type" => "urn:ietf:params:oauth:token-type:jwt",
      "token_url" => "http://127.0.0.1:#{sts_bypass.port}/v1/token",
      "service_account_impersonation_url" =>
        "http://127.0.0.1:#{iam_bypass.port}/v1/projects/-/serviceAccounts/waarn@test-proj.iam.gserviceaccount.com:generateAccessToken",
      "credential_source" => %{
        "file" => subject_token_file,
        "format" => %{"type" => "text"}
      }
    }

    File.write!(wif_file, Jason.encode!(wif_config))

    Bypass.expect_once(sts_bypass, "POST", "/v1/token", fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      params = URI.decode_query(raw)

      assert params["grant_type"] == "urn:ietf:params:oauth:grant-type:token-exchange"
      assert params["requested_token_type"] == "urn:ietf:params:oauth:token-type:access_token"
      assert params["subject_token_type"] == "urn:ietf:params:oauth:token-type:jwt"
      assert params["subject_token"] == "k8s-oidc-jwt-token"
      assert params["audience"] == wif_config["audience"]
      assert params["scope"] == "https://www.googleapis.com/auth/cloud-platform"

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "access_token" => "sts-federated-token",
          "token_type" => "Bearer",
          "expires_in" => 3600
        })
      )
    end)

    Bypass.expect_once(
      iam_bypass,
      "POST",
      "/v1/projects/-/serviceAccounts/waarn@test-proj.iam.gserviceaccount.com:generateAccessToken",
      fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer sts-federated-token"]
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        assert Jason.decode!(raw) == %{
                 "scope" => ["https://www.googleapis.com/auth/cloud-platform"]
               }

        expire_time =
          DateTime.utc_now()
          |> DateTime.add(3600, :second)
          |> DateTime.truncate(:second)
          |> DateTime.to_iso8601()

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            "accessToken" => "ya29.impersonated-sa-token",
            "expireTime" => expire_time
          })
        )
      end
    )

    Bypass.expect(
      vertex_bypass,
      "POST",
      "/v1/projects/test-proj/locations/us-central1/publishers/google/models/gemini-2.5-flash:generateContent",
      fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == [
                 "Bearer ya29.impersonated-sa-token"
               ]

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            "candidates" => [
              %{
                "content" => %{"role" => "model", "parts" => [%{"text" => "hello from wif"}]},
                "finishReason" => "STOP"
              }
            ],
            "usageMetadata" => %{
              "promptTokenCount" => 5,
              "candidatesTokenCount" => 3,
              "totalTokenCount" => 8
            }
          })
        )
      end
    )

    deployment = %{
      model_name: "gemini-wif",
      provider: :vertex,
      model: "gemini-2.5-flash",
      project_id: "test-proj",
      location: "us-central1",
      api_base: "http://127.0.0.1:#{vertex_bypass.port}",
      credentials_file: wif_file,
      headers: %{}
    }

    assert {:ok, resp} =
             Vertex.chat_completion(deployment, %{
               "model" => "gemini-wif",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })

    assert get_in(resp, ["choices", Access.at(0), "message", "content"]) == "hello from wif"

    assert {:ok, resp2} =
             Vertex.chat_completion(deployment, %{
               "model" => "gemini-wif",
               "messages" => [%{"role" => "user", "content" => "cached"}]
             })

    assert get_in(resp2, ["choices", Access.at(0), "message", "content"]) == "hello from wif"
  end

  test "refreshes cached GCP tokens once expired" do
    counter = :counters.new(1, [])
    now = System.os_time(:second)

    fetch_fun = fn ->
      :counters.add(counter, 1, 1)
      n = :counters.get(counter, 1)
      {:ok, %{token: "tok-#{n}", expires: now - 1}}
    end

    assert {:ok, "tok-1"} = GcpTokenCache.fetch(:expired_key, fetch_fun)
    assert {:ok, "tok-2"} = GcpTokenCache.fetch(:expired_key, fetch_fun)
    assert :counters.get(counter, 1) == 2
  end

  test "supports direct WIF federation without service account impersonation", %{tmp_dir: tmp_dir} do
    sts_bypass = Bypass.open()
    vertex_bypass = Bypass.open()

    subject_token_file = Path.join(tmp_dir, "direct-token")
    File.write!(subject_token_file, "direct-oidc-jwt")

    wif_file = Path.join(tmp_dir, "wif-direct.json")

    File.write!(
      wif_file,
      Jason.encode!(%{
        "type" => "external_account",
        "audience" =>
          "//iam.googleapis.com/projects/123456/locations/global/workloadIdentityPools/k8s/providers/eks",
        "subject_token_type" => "urn:ietf:params:oauth:token-type:jwt",
        "token_url" => "http://127.0.0.1:#{sts_bypass.port}/v1/token",
        "credential_source" => %{"file" => subject_token_file}
      })
    )

    Bypass.expect_once(sts_bypass, "POST", "/v1/token", fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "access_token" => "sts-direct-access-token",
          "token_type" => "Bearer",
          "expires_in" => 3600
        })
      )
    end)

    Bypass.expect_once(
      vertex_bypass,
      "POST",
      "/v1/projects/test-proj/locations/global/publishers/google/models/gemini-2.5-flash:generateContent",
      fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == [
                 "Bearer sts-direct-access-token"
               ]

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{
            "candidates" => [
              %{
                "content" => %{"role" => "model", "parts" => [%{"text" => "direct ok"}]},
                "finishReason" => "STOP"
              }
            ],
            "usageMetadata" => %{
              "promptTokenCount" => 2,
              "candidatesTokenCount" => 2,
              "totalTokenCount" => 4
            }
          })
        )
      end
    )

    deployment = %{
      model_name: "gemini-wif-direct",
      provider: :vertex,
      model: "gemini-2.5-flash",
      project_id: "test-proj",
      location: "global",
      api_base: "http://127.0.0.1:#{vertex_bypass.port}",
      credentials_file: wif_file,
      headers: %{}
    }

    assert {:ok, resp} =
             Vertex.chat_completion(deployment, %{
               "model" => "gemini-wif-direct",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })

    assert get_in(resp, ["choices", Access.at(0), "message", "content"]) == "direct ok"
  end

  test "returns config error for unsupported credentials_file format", %{tmp_dir: tmp_dir} do
    bad_file = Path.join(tmp_dir, "unsupported.json")
    File.write!(bad_file, Jason.encode!(%{"type" => "unknown_type"}))

    deployment = %{
      model_name: "gemini-bad",
      provider: :vertex,
      model: "gemini-2.5-flash",
      project_id: "test-proj",
      location: "us-central1",
      credentials_file: bad_file,
      headers: %{}
    }

    assert {:error, {:config_error, "vertex credentials unavailable or invalid"}} =
             Vertex.chat_completion(deployment, %{
               "model" => "gemini-bad",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })
  end
end
