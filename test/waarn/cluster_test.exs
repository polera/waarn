defmodule Waarn.ClusterTest do
  use ExUnit.Case, async: false

  alias Waarn.{Auth, Budget, Cache, Config}
  alias Waarn.Router.DeploymentTracker

  setup do
    Auth.reset()
    Budget.reset()
    Cache.reset()
    DeploymentTracker.reset()
    Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
    Config.put_guardrails([])

    on_exit(fn ->
      Auth.reset()
      Budget.reset()
      Cache.reset()
      DeploymentTracker.reset()
      Config.put_cache_settings(%{enabled: false, ttl_seconds: 300})
      Config.put_guardrails([])
    end)

    :ok
  end

  test "remote classifier edits preserve local YAML-only settings" do
    original = Config.classifier_settings()

    Config.apply_remote_classifier_settings(%{
      original
      | api_key: "local-key",
        api_base: "https://local.example"
    })

    on_exit(fn -> Config.apply_remote_classifier_settings(original) end)

    send(
      Waarn.Cluster,
      {:cluster_event, :remote@node,
       {:classifier_settings, %{enabled: true, model: "remote-model", routes: %{}}}}
    )

    _ = :sys.get_state(Waarn.Cluster)

    assert %{
             enabled: true,
             model: "remote-model",
             api_key: "local-key",
             api_base: "https://local.example"
           } = Config.classifier_settings()
  end

  test "remote classifier provider changes do not reuse another provider's connection" do
    original = Config.classifier_settings()
    on_exit(fn -> Config.apply_remote_classifier_settings(original) end)

    Config.apply_remote_classifier_settings(%{
      original
      | provider: :jev,
        model: "private-jev-model",
        credential_name: "jev-default",
        api_base: "https://jev.example",
        api_key: "local-secret"
    })

    send(
      Waarn.Cluster,
      {:cluster_event, :remote@node, {:classifier_settings, %{provider: :gemini, enabled: true}}}
    )

    _ = :sys.get_state(Waarn.Cluster)

    assert %{
             provider: :gemini,
             model: "gemini-decision-2",
             credential_name: nil,
             api_base: "https://generativelanguage.googleapis.com",
             api_key: nil
           } = Config.classifier_settings()
  end

  test "applies remote deployment cooldown and clear events" do
    send(Waarn.Cluster, {:cluster_event, :remote@node, {:deployment_failure, "dep-x", 1, 60_000}})
    _ = :sys.get_state(Waarn.Cluster)
    assert DeploymentTracker.in_cooldown?("dep-x")

    send(Waarn.Cluster, {:cluster_event, :remote@node, {:deployment_clear_cooldown, "dep-x"}})
    _ = :sys.get_state(Waarn.Cluster)
    refute DeploymentTracker.in_cooldown?("dep-x")
  end

  test "applies remote virtual key upsert and revocation events" do
    raw = "sk-waarn-remote-key-123"
    hash = Auth.hash_key(raw)

    record = %{
      id: Ecto.UUID.generate(),
      type: :virtual_key,
      key_prefix: "sk-waarn-remo",
      key_hash: hash,
      organization_id: nil,
      team_id: nil,
      user_id: nil,
      allowed_models: ["gpt-4o-mini"],
      max_budget_usd: 5.0,
      rpm_limit: 10,
      tpm_limit: nil,
      expires_at: nil,
      inserted_at: DateTime.utc_now(),
      updated_at: DateTime.utc_now()
    }

    send(Waarn.Cluster, {:cluster_event, :remote@node, {:key_upsert, record}})
    _ = :sys.get_state(Waarn.Cluster)
    assert {:ok, %{id: id}} = Auth.authenticate(raw)
    assert id == record.id

    send(Waarn.Cluster, {:cluster_event, :remote@node, {:key_delete, hash, record.id}})
    _ = :sys.get_state(Waarn.Cluster)
    assert {:error, :invalid_api_key} = Auth.authenticate(raw)
  end

  test "applies remote spend, cache settings, and guardrails while ignoring self-originated echoes" do
    send(Waarn.Cluster, {:cluster_event, :remote@node, {:spend_add, {:key, "k1"}, 1.25}})
    send(Waarn.Cluster, {:cluster_event, Node.self(), {:spend_add, {:key, "k1"}, 9.99}})
    _ = :sys.get_state(Waarn.Cluster)
    assert Budget.current_spend({:key, "k1"}) == 1.25

    send(
      Waarn.Cluster,
      {:cluster_event, :remote@node, {:cache_settings, %{enabled: true, ttl_seconds: 90}}}
    )

    send(
      Waarn.Cluster,
      {:cluster_event, :remote@node, {:guardrails, [%{type: :max_tokens, max_tokens_limit: 256}]}}
    )

    _ = :sys.get_state(Waarn.Cluster)
    assert Config.cache_settings() == %{enabled: true, ttl_seconds: 90}
    assert Config.guardrails() == [%{type: :max_tokens, max_tokens_limit: 256}]
  end
end
