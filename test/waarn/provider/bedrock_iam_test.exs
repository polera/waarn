defmodule Waarn.Provider.BedrockIamTest do
  use ExUnit.Case, async: false

  alias Waarn.CloudAuth.AwsCredentials
  alias Waarn.Provider.Bedrock

  @env_keys [
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "AWS_SESSION_TOKEN",
    "AWS_REGION",
    "AWS_DEFAULT_REGION",
    "AWS_CONTAINER_CREDENTIALS_FULL_URI",
    "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE"
  ]

  setup do
    orig_env = Map.new(@env_keys, fn key -> {key, System.get_env(key)} end)
    orig_aws_iam = Application.get_env(:waarn, :aws_iam_auth, false)
    orig_providers = Application.get_env(:aws_credentials, :credential_providers, [])
    Enum.each(@env_keys, &System.delete_env/1)
    Application.put_env(:waarn, :aws_iam_auth, false)
    Application.put_env(:aws_credentials, :credential_providers, [])

    on_exit(fn ->
      Enum.each(orig_env, fn
        {key, nil} -> System.delete_env(key)
        {key, val} -> System.put_env(key, val)
      end)

      Application.put_env(:waarn, :aws_iam_auth, orig_aws_iam)
      Application.put_env(:aws_credentials, :credential_providers, orig_providers)

      if pid = Process.whereis(AwsCredentials) do
        GenServer.stop(pid)
      end
    end)

    :ok
  end

  test "uses 30s initial retry delay with exponential backoff capped at 30 minutes" do
    assert AwsCredentials.next_retry_delay_ms(0) == 30_000
    assert AwsCredentials.next_retry_delay_ms(1) == 60_000
    assert AwsCredentials.next_retry_delay_ms(2) == 120_000
    assert AwsCredentials.next_retry_delay_ms(3) == 240_000
    assert AwsCredentials.next_retry_delay_ms(4) == 480_000
    assert AwsCredentials.next_retry_delay_ms(5) == 960_000
    assert AwsCredentials.next_retry_delay_ms(6) == 1_800_000
    assert AwsCredentials.next_retry_delay_ms(10) == 1_800_000
  end

  test "backs off on failures and resets retry attempt after a successful refresh" do
    counter = :counters.new(1, [])

    fetcher = fn ->
      case :counters.get(counter, 1) do
        n when n < 2 ->
          :counters.add(counter, 1, 1)
          {:error, :no_credentials}

        _ ->
          {:ok,
           %{
             access_key_id: "ASIABACKOFF",
             secret_access_key: "secret",
             token: "tok"
           }, :infinity}
      end
    end

    {:ok, pid} = AwsCredentials.start_link(fetcher: fetcher)
    state_after_init = :sys.get_state(pid)
    assert state_after_init.retry_attempt == 1
    assert AwsCredentials.get_credentials() == :undefined

    assert AwsCredentials.force_refresh() == :undefined
    assert :sys.get_state(pid).retry_attempt == 2

    assert %{access_key_id: "ASIABACKOFF"} = AwsCredentials.force_refresh()
    assert :sys.get_state(pid).retry_attempt == 0
  end

  test "does not start AwsCredentials or assume IAM roles when WAARN_AWS_IAM_AUTH is disabled" do
    assert Process.whereis(AwsCredentials) == nil

    deployment = %{
      model_name: "bedrock-disabled",
      provider: :bedrock,
      model: "anthropic.claude-3-5-sonnet-20241022-v2:0",
      headers: %{}
    }

    assert {:error, {:config_error, message}} =
             Bedrock.chat_completion(deployment, %{
               "model" => "bedrock-disabled",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })

    assert message =~ "WAARN_AWS_IAM_AUTH=true"
  end

  test "signs Bedrock requests with IAM role credentials fetched via EKS Pod Identity when enabled" do
    eks_bypass = Bypass.open()
    bedrock_bypass = Bypass.open()

    tmp_dir =
      Path.join(System.tmp_dir!(), "waarn-eks-token-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    token_file = Path.join(tmp_dir, "eks-pod-identity-token")
    File.write!(token_file, "eks-projected-jwt-token")
    on_exit(fn -> File.rm_rf!(tmp_dir) end)

    expires_at =
      DateTime.utc_now()
      |> DateTime.add(3600, :second)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    Bypass.expect_once(eks_bypass, "GET", "/v1/credentials", fn conn ->
      assert Plug.Conn.get_req_header(conn, "authorization") == ["eks-projected-jwt-token"]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "AccessKeyId" => "ASIAIOSFODNN7EXAMPLE",
          "SecretAccessKey" => "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
          "Token" => "FwoGZXIvYXdzEBYaDExampleSessionToken",
          "Expiration" => expires_at
        })
      )
    end)

    System.put_env(
      "AWS_CONTAINER_CREDENTIALS_FULL_URI",
      "http://127.0.0.1:#{eks_bypass.port}/v1/credentials"
    )

    System.put_env("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE", token_file)
    System.put_env("AWS_REGION", "us-west-2")
    Application.put_env(:waarn, :aws_iam_auth, true)
    Application.put_env(:aws_credentials, :credential_providers, [:aws_credentials_eks])
    {:ok, pid} = AwsCredentials.start_link()
    _ = :sys.get_state(pid)

    Bypass.expect_once(bedrock_bypass, fn conn ->
      [auth] = Plug.Conn.get_req_header(conn, "authorization")
      assert String.contains?(auth, "Credential=ASIAIOSFODNN7EXAMPLE/")
      assert String.contains?(auth, "/us-west-2/bedrock/aws4_request")

      assert Plug.Conn.get_req_header(conn, "x-amz-security-token") == [
               "FwoGZXIvYXdzEBYaDExampleSessionToken"
             ]

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{
          "output" => %{"message" => %{"role" => "assistant", "content" => [%{"text" => "ok"}]}},
          "stopReason" => "end_turn",
          "usage" => %{"inputTokens" => 3, "outputTokens" => 1, "totalTokens" => 4}
        })
      )
    end)

    deployment = %{
      model_name: "bedrock-iam",
      provider: :bedrock,
      model: "anthropic.claude-3-5-sonnet-20241022-v2:0",
      api_base: "http://127.0.0.1:#{bedrock_bypass.port}",
      headers: %{}
    }

    assert {:ok, resp} =
             Bedrock.chat_completion(deployment, %{
               "model" => "bedrock-iam",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })

    assert get_in(resp, ["choices", Access.at(0), "message", "content"]) == "ok"
  end

  test "returns config error when explicit deployment credentials are partial" do
    deployment = %{
      model_name: "bedrock-partial",
      provider: :bedrock,
      model: "anthropic.claude-3-5-sonnet-20241022-v2:0",
      aws_access_key_id: "AKIAONLY",
      headers: %{}
    }

    assert {:error, {:config_error, "missing aws_secret_access_key for bedrock deployment"}} =
             Bedrock.chat_completion(deployment, %{
               "model" => "bedrock-partial",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })
  end

  test "returns config error when IAM auth is enabled but no credentials are available" do
    Application.put_env(:waarn, :aws_iam_auth, true)

    deployment = %{
      model_name: "bedrock-none",
      provider: :bedrock,
      model: "anthropic.claude-3-5-sonnet-20241022-v2:0",
      headers: %{}
    }

    assert {:error, {:config_error, "missing aws credentials for bedrock deployment"}} =
             Bedrock.chat_completion(deployment, %{
               "model" => "bedrock-none",
               "messages" => [%{"role" => "user", "content" => "hi"}]
             })
  end
end
