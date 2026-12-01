defmodule WaarnWeb.MediaTest do
  use WaarnWeb.ConnCase, async: false

  setup %{conn: conn} do
    Waarn.Auth.reset()
    {:ok, %{key: api_key}} = Waarn.Auth.generate_key()

    on_exit(fn -> Waarn.Auth.reset() end)

    bypass = Bypass.open()

    Waarn.Config.put_models([
      %{
        id: "openai-media",
        model_name: "openai-media",
        provider: :openai,
        model: "gpt-image-1",
        api_base: "http://localhost:#{bypass.port}/v1",
        api_key: "sk-test"
      },
      %{
        id: "vertex-imagen",
        model_name: "imagen-3",
        provider: :vertex,
        model: "imagen-3.0-generate-002",
        project_id: "proj-1",
        location: "us-central1",
        api_base: "http://localhost:#{bypass.port}",
        access_token: "ya29.test"
      },
      %{
        id: "anthropic-text",
        model_name: "claude-only",
        provider: :anthropic,
        model: "claude-sonnet-4-20250514",
        api_base: "http://localhost:#{bypass.port}",
        api_key: "sk-ant"
      }
    ])

    {:ok,
     conn: put_req_header(conn, "authorization", "Bearer #{api_key}"),
     api_key: api_key,
     bypass: bypass}
  end

  test "POST /v1/images/generations routes to Vertex Imagen and maps b64_json", %{
    conn: conn,
    bypass: bypass
  } do
    path =
      "/v1/projects/proj-1/locations/us-central1/publishers/google/models/imagen-3.0-generate-002:predict"

    Bypass.expect_once(bypass, "POST", path, fn upstream ->
      {:ok, raw, upstream} = Plug.Conn.read_body(upstream)
      body = Jason.decode!(raw)
      assert body["instances"] == [%{"prompt" => "minimalist lighthouse"}]
      assert body["parameters"] == %{"sampleCount" => 1}

      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{"predictions" => [%{"bytesBase64Encoded" => "iVBORw0KGgo="}]})
      )
    end)

    resp =
      post(conn, "/v1/images/generations", %{
        "model" => "imagen-3",
        "prompt" => "minimalist lighthouse",
        "n" => 1
      })

    body = json_response(resp, 200)
    assert body["data"] == [%{"b64_json" => "iVBORw0KGgo="}]
  end

  test "POST /v1/audio/speech returns binary audio stream", %{conn: conn, bypass: bypass} do
    Bypass.expect_once(bypass, "POST", "/v1/audio/speech", fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("audio/mpeg")
      |> Plug.Conn.resp(200, <<1, 2, 3, 4>>)
    end)

    resp =
      post(conn, "/v1/audio/speech", %{
        "model" => "openai-media",
        "input" => "hello",
        "voice" => "alloy"
      })

    assert resp.status == 200
    assert get_resp_header(resp, "content-type") |> List.first() =~ "audio/mpeg"
    assert resp.resp_body == <<1, 2, 3, 4>>
  end

  test "POST /v1/audio/transcriptions forwards multipart audio upload", %{
    conn: conn,
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "POST", "/v1/audio/transcriptions", fn upstream ->
      {:ok, raw, upstream} = Plug.Conn.read_body(upstream)
      assert raw =~ "gpt-image-1"
      assert raw =~ "FAKEAUDIO"

      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(200, Jason.encode!(%{"text" => "transcribed text"}))
    end)

    tmp = Path.join(System.tmp_dir!(), "waarn_test_audio.mp3")
    File.write!(tmp, "FAKEAUDIO")
    on_exit(fn -> File.rm(tmp) end)

    upload = %Plug.Upload{path: tmp, filename: "sample.mp3", content_type: "audio/mpeg"}

    resp =
      post(conn, "/v1/audio/transcriptions", %{
        "model" => "openai-media",
        "file" => upload
      })

    assert json_response(resp, 200) == %{"text" => "transcribed text"}
  end

  test "POST /v1/rerank forwards rerank request and rejects unsupported provider cleanly", %{
    conn: conn,
    api_key: api_key,
    bypass: bypass
  } do
    Bypass.expect_once(bypass, "POST", "/v1/rerank", fn upstream ->
      upstream
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        200,
        Jason.encode!(%{"results" => [%{"index" => 1, "relevance_score" => 0.95}]})
      )
    end)

    resp =
      post(conn, "/v1/rerank", %{
        "model" => "openai-media",
        "query" => "elixir",
        "documents" => ["python", "beam otp"]
      })

    assert json_response(resp, 200) == %{
             "results" => [%{"index" => 1, "relevance_score" => 0.95}]
           }

    unsupported =
      post(authed_conn(api_key), "/v1/rerank", %{
        "model" => "claude-only",
        "query" => "elixir",
        "documents" => ["beam"]
      })

    assert unsupported.status == 400
  end
end
