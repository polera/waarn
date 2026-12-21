defmodule Waarn.ConfigTest do
  use ExUnit.Case, async: false

  alias Waarn.Budget.Pricing
  alias Waarn.Config

  setup do
    Config.put_models([])

    on_exit(fn ->
      Config.put_models([])
    end)

    :ok
  end

  @tag :tmp_dir
  test "classifier YAML normalizes provider and uses provider-specific defaults", %{tmp_dir: dir} do
    path = Path.join(dir, "classifier.yaml")

    File.write!(path, "classifier_settings:\n  provider: gemini\n  enabled: true\n")
    {_, _, _, _, gemini} = Config.load_file(path)

    assert %{
             enabled: true,
             provider: :gemini,
             model: "gemini-decision-2",
             credential_name: nil,
             api_base: "https://generativelanguage.googleapis.com",
             api_key: nil
           } = gemini

    File.write!(path, """
    classifier_settings:
      provider: gemini
      model: custom-gemini
      api_base: https://gemini.example
      api_key: local-gemini-key
      credential_name: custom-gemini-credential
    """)

    {_, _, _, _, custom} = Config.load_file(path)

    assert %{
             provider: :gemini,
             model: "custom-gemini",
             api_base: "https://gemini.example",
             api_key: "local-gemini-key",
             credential_name: "custom-gemini-credential"
           } = custom

    File.write!(path, "classifier_settings:\n  enabled: true\n")
    {_, _, _, _, jev} = Config.load_file(path)
    assert %{provider: :jev, model: "jev-latest", api_base: "https://api.typesafe.ai"} = jev

    File.write!(path, "classifier_settings:\n  provider: invalid\n")
    assert_raise ArgumentError, fn -> Config.load_file(path) end
  end

  test "switching classifier providers resets inherited connection settings" do
    original = Config.classifier_settings()
    on_exit(fn -> Config.put_classifier_settings(original) end)

    assert :ok =
             Config.put_classifier_settings(%{
               enabled: true,
               provider: :jev,
               model: "private-jev-model",
               credential_name: "private-jev-credential",
               api_base: "https://jev.example",
               api_key: "jev-secret",
               routes: %{"auto" => %{default_model: "fallback"}}
             })

    current = Config.classifier_settings()
    assert :ok = Config.put_classifier_settings(%{current | provider: :gemini})

    assert %{
             provider: :gemini,
             model: "gemini-decision-2",
             credential_name: nil,
             api_base: "https://generativelanguage.googleapis.com",
             api_key: nil,
             routes: %{"auto" => _}
           } = Config.classifier_settings()

    assert [%{provider: :gemini, model_name: "auto"}] = Config.list_models()

    assert {:error, :unsupported_classifier_provider} =
             Config.put_classifier_settings(%{provider: :other})

    assert Config.classifier_settings().provider == :gemini

    gemini = %{
      Config.classifier_settings()
      | model: "custom-gemini",
        credential_name: "gemini-credential",
        api_base: "https://gemini.example",
        api_key: "gemini-secret"
    }

    assert :ok = Config.put_classifier_settings(gemini)
    assert :ok = Config.put_classifier_settings(%{gemini | provider: :jev})

    assert %{
             provider: :jev,
             model: "jev-latest",
             credential_name: nil,
             api_base: "https://api.typesafe.ai",
             api_key: nil
           } = Config.classifier_settings()
  end

  test "YAML deployments receive deterministic valid UUIDs" do
    {models_a, _, _, _, _} = Config.load_file("waarn.yaml")
    {models_b, _, _, _, _} = Config.load_file("waarn.yaml")

    deps_a = models_a |> Map.values() |> List.flatten()
    deps_b = models_b |> Map.values() |> List.flatten()

    assert deps_a != []
    assert Enum.map(deps_a, & &1.id) == Enum.map(deps_b, & &1.id)

    Enum.each(deps_a, fn dep ->
      assert {:ok, _} = Ecto.UUID.dump(dep.id)
    end)
  end

  @tag :tmp_dir
  test "YAML model_info normalizes capabilities and upsert_deployment preserves them", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "models.yaml")

    File.write!(path, """
    model_list:
      - model_name: gemini-4-helium
        params:
          provider: vertex
          model: gemini-4-helium
          project_id: proj-1
          location: global
        model_info:
          supports_reasoning: true
          supports_function_calling: "true"
          supports_vision: false
          max_input_tokens: 1048576
          max_output_tokens: 0
          input_cost_per_token: 0.0000015
          output_cost_per_token: -1
          reasoning_effort_levels: ["Minimal", "low", "LOW", "xhigh", ""]
          default_reasoning_effort: "High"
    """)

    {models, _, _, _, _} = Config.load_file(path)
    [deployment] = Map.fetch!(models, "gemini-4-helium")

    assert deployment.model_info == %{
             "supports_reasoning" => true,
             "supports_function_calling" => true,
             "supports_vision" => false,
             "max_input_tokens" => 1_048_576,
             "input_cost_per_token" => 1.5e-6,
             "reasoning_effort_levels" => ["minimal", "low", "xhigh"],
             "default_reasoning_effort" => "high"
           }

    assert {:ok, created} =
             Config.upsert_deployment(%{
               model_name: "gemini-4-helium",
               provider: :vertex,
               model: "gemini-4-helium",
               project_id: "proj-1",
               location: "global",
               model_info: deployment.model_info
             })

    assert {:ok, updated} =
             Config.upsert_deployment(%{
               id: created.id,
               location: "us-central1"
             })

    assert updated.location == "us-central1"
    assert updated.model_info == deployment.model_info

    assert {:ok, replaced} =
             Config.upsert_deployment(%{
               id: created.id,
               model_info: %{"reasoning_effort_levels" => ["low", "high"]}
             })

    assert replaced.model_info == %{"reasoning_effort_levels" => ["low", "high"]}
  end

  test "the default config routes to bundled models with token pricing" do
    {models, router, _, _, classifier} = Config.load_file("waarn.yaml")
    %{default_model: default_model, label_map: label_map} = classifier.routes["auto"]

    assert [_ | _] = router.fallbacks[default_model]

    fallback_models = Map.keys(router.fallbacks) ++ List.flatten(Map.values(router.fallbacks))
    routed_models = [default_model | Map.values(label_map)] ++ fallback_models

    for name <- Enum.uniq(routed_models) do
      assert [_ | _] = Map.fetch!(models, name)
    end

    for deployment <- List.flatten(Map.values(models)), deployment.provider != :openrouter do
      {input, output} = Pricing.lookup(deployment.model)
      assert input > 0 and output > 0, "missing token pricing for #{deployment.model}"
    end
  end

  test "waarn.yaml local-kafka sink respects WAARN_KAFKA_SINK_ENABLED and WAARN_KAFKA_SINK_FORMAT" do
    prev_enabled = System.get_env("WAARN_KAFKA_SINK_ENABLED")
    prev_format = System.get_env("WAARN_KAFKA_SINK_FORMAT")

    on_exit(fn ->
      if prev_enabled,
        do: System.put_env("WAARN_KAFKA_SINK_ENABLED", prev_enabled),
        else: System.delete_env("WAARN_KAFKA_SINK_ENABLED")

      if prev_format,
        do: System.put_env("WAARN_KAFKA_SINK_FORMAT", prev_format),
        else: System.delete_env("WAARN_KAFKA_SINK_FORMAT")
    end)

    System.delete_env("WAARN_KAFKA_SINK_ENABLED")
    System.delete_env("WAARN_KAFKA_SINK_FORMAT")

    assert [
             %{
               name: "local-kafka",
               type: :kafka,
               enabled: false,
               format: :protobuf,
               brokers: ["kafka:9092"],
               topic: "waarn.prompt_responses.v1"
             }
           ] = Config.load_sinks_from_file("waarn.yaml")

    System.put_env("WAARN_KAFKA_SINK_ENABLED", "true")
    System.put_env("WAARN_KAFKA_SINK_FORMAT", "json")

    assert [
             %{
               name: "local-kafka",
               enabled: true,
               format: :json
             }
           ] = Config.load_sinks_from_file("waarn.yaml")
  end

  test "merge_repo_deployments adds DB deployments, overrides YAML edits, and suppresses disabled ones" do
    yaml_edit_id = Ecto.UUID.generate()
    yaml_delete_id = Ecto.UUID.generate()
    db_only_id = Ecto.UUID.generate()

    Config.put_models([
      %{
        id: yaml_edit_id,
        model_name: "gpt-4o-mini",
        provider: :openai,
        model: "gpt-4o-mini",
        weight: 1,
        priority: 0
      },
      %{
        id: yaml_delete_id,
        model_name: "bedrock-claude",
        provider: :bedrock,
        model: "anthropic.claude-3-5-sonnet-20241022-v2:0",
        weight: 1,
        priority: 0
      }
    ])

    :ok =
      Config.merge_repo_deployments([
        %{
          id: Ecto.UUID.dump!(yaml_edit_id),
          model_name: "gpt-4o-mini",
          provider: "openai",
          provider_model: "gpt-4o-mini-2024-07-18",
          config: %{"credential_name" => "openai-prod"},
          weight: 5,
          priority: 1,
          enabled: true
        },
        %{
          id: Ecto.UUID.dump!(yaml_delete_id),
          model_name: "bedrock-claude",
          provider: "bedrock",
          provider_model: "anthropic.claude-3-5-sonnet-20241022-v2:0",
          config: %{},
          weight: 1,
          priority: 0,
          enabled: false
        },
        %{
          id: Ecto.UUID.dump!(db_only_id),
          model_name: "gemini4-neon",
          provider: "openrouter",
          provider_model: "google/gemini-4-neon",
          config: %{"credential_name" => "openrouter-default"},
          weight: 1,
          priority: 0,
          enabled: true
        }
      ])

    assert {:ok, edited} = Config.fetch_model("gpt-4o-mini")
    assert edited.model == "gpt-4o-mini-2024-07-18"
    assert edited.credential_name == "openai-prod"
    assert edited.weight == 5

    assert {:error, :model_not_found} = Config.fetch_model("bedrock-claude")

    assert {:ok, created} = Config.fetch_model("gemini4-neon")
    assert created.provider == :openrouter
    assert created.model == "google/gemini-4-neon"
    assert created.credential_name == "openrouter-default"
  end

  test "serializes concurrent deployment and classifier route upserts without losing writes" do
    prev_models = Config.list_models()
    prev_classifier = Config.classifier_settings()

    on_exit(fn ->
      Config.put_models(prev_models)
      Config.put_classifier_settings(prev_classifier)
    end)

    deployment_tasks =
      for idx <- 1..20 do
        Task.async(fn ->
          Config.upsert_deployment(%{
            "model_name" => "concurrent-model-#{idx}",
            "provider" => "openai",
            "model" => "gpt-4o-mini"
          })
        end)
      end

    assert Enum.all?(Task.await_many(deployment_tasks, 5_000), &match?({:ok, _}, &1))

    for idx <- 1..20 do
      assert {:ok, _} = Config.fetch_model("concurrent-model-#{idx}")
    end

    route_tasks =
      for idx <- 1..20 do
        Task.async(fn ->
          Config.upsert_classifier_route("concurrent-route-#{idx}", %{
            "default_model" => "concurrent-model-#{idx}",
            "choices" => %{"fast" => "concurrent-model-#{idx}"}
          })
        end)
      end

    assert Enum.all?(Task.await_many(route_tasks, 5_000), &match?({:ok, _}, &1))

    routes = Config.classifier_settings().routes

    for idx <- 1..20 do
      assert Map.has_key?(routes, "concurrent-route-#{idx}")
    end
  end
end
