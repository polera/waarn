defmodule Waarn.RoutingSettingsPersistenceTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Waarn.{Config, Repo}
  alias Waarn.Queries.RoutingSettings

  test "does not change runtime settings or routes when the configured repo is unavailable" do
    classifier = Config.classifier_settings()
    router = Config.router_settings()
    cache = Config.cache_settings()
    guardrails = Config.guardrails()
    previous = Application.fetch_env(:waarn, :start_repo)
    Application.put_env(:waarn, :start_repo, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:waarn, :start_repo, value)
        :error -> Application.delete_env(:waarn, :start_repo)
      end
    end)

    assert {:error, :persistence_failed} = Config.put_router_settings(%{num_retries: 10})

    assert {:error, :persistence_failed} =
             Config.put_classifier_settings(%{classifier | enabled: not classifier.enabled})

    assert {:error, :persistence_failed} =
             Config.upsert_classifier_route("not-saved", %{default_model: "fallback"})

    assert {:error, :persistence_failed} = Config.put_cache_settings(%{ttl_seconds: 30})
    assert {:error, :persistence_failed} = Config.put_guardrails([])
    assert Config.router_settings() == router
    assert Config.classifier_settings() == classifier
    assert Config.cache_settings() == cache
    assert Config.guardrails() == guardrails
  end

  @tag :tmp_dir
  @tag skip: if(is_nil(System.get_env("WAARN_TEST_DATABASE_URL")), do: "No test database URL")
  test "restores router settings and classifier route edits and deletions after restart", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "waarn.yaml")

    File.write!(path, """
    router_settings:
      fallbacks:
        primary: [yaml-fallback]
    cache_settings:
      enabled: true
      ttl_seconds: 75
    guardrails:
      - type: max_tokens
        max_tokens_limit: 250
    classifier_settings:
      api_key: yaml-only-test-key
      routes:
        auto:
          default_model: yaml-fallback
    """)

    start_supervised!(
      {Repo, url: System.fetch_env!("WAARN_TEST_DATABASE_URL"), pool: Sandbox, pool_size: 2}
    )

    Ecto.Migrator.run(Repo, :up, all: true)
    :ok = Sandbox.mode(Repo, :manual)
    :ok = Sandbox.checkout(Repo)
    :ok = Sandbox.mode(Repo, {:shared, self()})

    previous_path = Application.fetch_env(:waarn, :config_path)
    Application.put_env(:waarn, :config_path, path)

    on_exit(fn ->
      case previous_path do
        {:ok, value} -> Application.put_env(:waarn, :config_path, value)
        :error -> Application.delete_env(:waarn, :config_path)
      end

      restart_config()
    end)

    restart_config()
    assert Config.router_settings().fallbacks == %{"primary" => ["yaml-fallback"]}
    assert Config.classifier_settings().routes["auto"].default_model == "yaml-fallback"
    assert Config.cache_settings() == %{enabled: true, ttl_seconds: 75}
    assert [%{type: :max_tokens, max_tokens_limit: 250}] = Config.guardrails()
    assert :ok = Config.put_cache_settings(%{enabled: false, ttl_seconds: 30})
    assert :ok = Config.put_guardrails([])

    assert :ok =
             Config.put_router_settings(%{
               routing_strategy: :least_latency,
               num_retries: 0,
               cooldown_time_ms: 12_000,
               failure_threshold: 4,
               fallbacks: %{}
             })

    assert :ok =
             Config.put_classifier_settings(%{
               Config.classifier_settings()
               | enabled: true,
                 model: "jev-custom",
                 credential_name: "classifier-credential",
                 timeout_ms: 1_200
             })

    assert {:ok, _} = Config.upsert_classifier_route("auto", %{default_model: "first-fallback"})

    assert {:ok, route} =
             Config.upsert_classifier_route("auto", %{
               default_model: "edited-fallback",
               min_confidence: 0.7,
               instructions: "Treat ${LITERAL_TEXT} as text",
               label_map: %{"fast" => "fast-model"},
               criteria: %{"fast" => "Short requests"},
               guardrail_nouls: %{"block" => %{instructions: "Block this", block_threshold: 0.9}}
             })

    router = Config.router_settings()
    restart_config()

    assert Config.router_settings() == router
    assert Config.cache_settings() == %{enabled: false, ttl_seconds: 30}
    assert Config.guardrails() == []

    assert %{
             enabled: true,
             model: "jev-custom",
             api_key: "yaml-only-test-key",
             credential_name: "classifier-credential",
             timeout_ms: 1_200,
             routes: %{"auto" => ^route}
           } = Config.classifier_settings()

    assert {:ok, rows} = RoutingSettings.list_routing_settings([])
    assert %{settings: saved} = Enum.find(rows, &(&1.name == "classifier"))
    refute Map.has_key?(saved, "api_key")

    assert :ok = Config.delete_classifier_route("auto")
    restart_config()
    assert Config.classifier_settings().enabled
    assert Config.classifier_settings().routes == %{}

    assert :ok =
             Config.put_classifier_settings(%{Config.classifier_settings() | provider: :gemini})

    assert {:ok, rows} = RoutingSettings.list_routing_settings([])

    assert %{settings: %{"provider" => "gemini", "model" => "gemini-decision-2"}} =
             Enum.find(rows, &(&1.name == "classifier"))

    assert {:ok, %{classifier: snapshot}} = Config.state_snapshot(:settings)

    assert %{
             provider: :gemini,
             api_key: nil,
             api_base: "https://generativelanguage.googleapis.com"
           } =
             snapshot

    restart_config()

    assert %{
             provider: :gemini,
             model: "gemini-decision-2",
             credential_name: nil,
             api_key: nil,
             api_base: "https://generativelanguage.googleapis.com"
           } = Config.classifier_settings()

    assert :ok = Config.put_classifier_settings(%{Config.classifier_settings() | provider: :jev})
    assert %{provider: :jev, api_key: "yaml-only-test-key"} = Config.classifier_settings()
    restart_config()
    assert %{provider: :jev, api_key: "yaml-only-test-key"} = Config.classifier_settings()

    assert {:ok, _} =
             RoutingSettings.upsert_routing_settings(
               name: "classifier",
               settings: %{enabled: true, model: "legacy-model", routes: %{}}
             )

    restart_config()

    assert %{provider: :jev, model: "legacy-model", api_key: "yaml-only-test-key"} =
             Config.classifier_settings()
  end

  defp restart_config do
    assert :ok = Supervisor.terminate_child(Waarn.Supervisor, Config)
    assert {:ok, _} = Supervisor.restart_child(Waarn.Supervisor, Config)
  end
end
