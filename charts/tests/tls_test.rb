require "minitest/autorun"
require "open3"
require "yaml"

class HelmTlsTest < Minitest::Test
  CHART = File.expand_path("../waarn", __dir__)
  BASE_VALUES = %w[
    image.repository=waarn
    postgresql.enabled=false
    valkey.enabled=false
    database.existingSecret=db
    cache.existingSecret=cache
    serviceMonitor.enabled=true
  ].freeze

  def render(*values)
    command = [ENV.fetch("HELM", "helm"), "template", "demo", CHART, "--namespace", "prod"]
    (BASE_VALUES + values).each { |value| command.concat(["--set", value]) }
    Open3.capture3(*command)
  end

  def resources(*values)
    output, error, status = render(*values)
    assert status.success?, error
    YAML.load_stream(output).compact
  end

  def resource(documents, kind, name)
    documents.find { |document| document["kind"] == kind && document.dig("metadata", "name") == name } ||
      flunk("Missing #{kind} #{name}")
  end

  def workload(documents)
    resource(documents, "Deployment", "demo-waarn").dig("spec", "template", "spec")
  end

  def test_http_remains_the_default
    documents = resources
    pod = workload(documents)
    container = pod.fetch("containers").first
    refute container.fetch("env").any? { |env| %w[TLS_CERT_FILE TLS_KEY_FILE].include?(env["name"]) }
    %w[startupProbe readinessProbe livenessProbe].each do |probe|
      refute container.dig(probe, "httpGet").key?("scheme")
    end
    refute pod.fetch("volumes").any? { |volume| volume["name"] == "tls" }
    endpoint = resource(documents, "ServiceMonitor", "demo-waarn").dig("spec", "endpoints").first
    refute endpoint.key?("scheme")
    refute endpoint.key?("tlsConfig")
    smoke = resource(documents, "Pod", "demo-waarn-http").dig("spec", "containers").first.fetch("args")
    assert_includes smoke, "http://demo-waarn:4000/ready"
    assert_includes smoke, "http://demo-waarn-ops:4001/"
    refute_includes smoke, "--insecure"
  end

  def test_tls_sets_both_listeners_probes_and_metrics_trust
    documents = resources(
      "tls.existingSecret=serving",
      "serviceMonitor.tlsConfig.serverName=metrics.example.test",
      "serviceMonitor.tlsConfig.ca.secret.name=metrics-ca",
      "serviceMonitor.tlsConfig.ca.secret.key=ca.crt",
      "serviceMonitor.tlsConfig.insecureSkipVerify=false"
    )
    pod = workload(documents)
    container = pod.fetch("containers").first
    env = container.fetch("env").each_with_object({}) { |item, result| result[item.fetch("name")] = item["value"] }
    assert_equal "/etc/waarn/tls/tls.crt", env["TLS_CERT_FILE"]
    assert_equal "/etc/waarn/tls/tls.key", env["TLS_KEY_FILE"]
    tls_volume = pod.fetch("volumes").find { |volume| volume["name"] == "tls" }.fetch("secret")
    assert_equal "serving", tls_volume.fetch("secretName")
    assert_equal %w[tls.crt tls.key], tls_volume.fetch("items").map { |item| item.fetch("key") }
    assert container.fetch("volumeMounts").any? { |mount| mount["name"] == "tls" && mount["readOnly"] }
    %w[startupProbe readinessProbe livenessProbe].each do |probe|
      assert_equal "HTTPS", container.dig(probe, "httpGet", "scheme")
    end
    %w[demo-waarn demo-waarn-ops].each do |name|
      assert_equal "https", resource(documents, "Service", name).dig("spec", "ports").first.fetch("appProtocol")
    end
    endpoint = resource(documents, "ServiceMonitor", "demo-waarn").dig("spec", "endpoints").first
    assert_equal "https", endpoint.fetch("scheme")
    assert_equal "metrics.example.test", endpoint.dig("tlsConfig", "serverName")
    assert_equal({"name" => "metrics-ca", "key" => "ca.crt"}, endpoint.dig("tlsConfig", "ca", "secret"))
    assert_equal false, endpoint.dig("tlsConfig", "insecureSkipVerify")
    smoke = resource(documents, "Pod", "demo-waarn-http").dig("spec", "containers").first.fetch("args")
    assert_includes smoke, "https://demo-waarn.prod.svc.cluster.local:4000/ready"
    assert_includes smoke, "https://demo-waarn-ops.prod.svc.cluster.local:4001/"
    refute_includes smoke, "--insecure"
    refute_includes smoke, "--cacert"
  end

  def test_smoke_test_can_validate_a_shared_certificate_name_with_a_custom_ca
    documents = resources(
      "tls.existingSecret=serving",
      "tls.test.serverName=waarn.example.test",
      "tls.test.caSecret=trusted-ca",
      "tls.test.caKey=custom.pem",
      "opsService.port=4000"
    )
    pod = resource(documents, "Pod", "demo-waarn-http").fetch("spec")
    args = pod.fetch("containers").first.fetch("args")
    first, second = args.each_slice(args.index("--next") + 1).to_a
    assert_includes first, "waarn.example.test:4000:demo-waarn.prod.svc.cluster.local:4000"
    assert_includes second, "waarn.example.test:4000:demo-waarn-ops.prod.svc.cluster.local:4000"
    assert_includes first, "https://waarn.example.test:4000/ready"
    assert_includes second, "https://waarn.example.test:4000/"
    assert_equal 2, args.count("--cacert")
    refute_includes args, "--insecure"
    ca = pod.fetch("volumes").find { |volume| volume["name"] == "test-ca" }.fetch("secret")
    assert_equal "trusted-ca", ca.fetch("secretName")
    assert_equal [{"key" => "custom.pem", "path" => "ca.crt"}], ca.fetch("items")
  end

  def test_smoke_test_supports_config_map_ca_and_explicit_insecure_mode
    documents = resources("tls.existingSecret=serving", "tls.test.caConfigMap=ca-bundle", "tls.test.insecureSkipVerify=true")
    pod = resource(documents, "Pod", "demo-waarn-http").fetch("spec")
    args = pod.fetch("containers").first.fetch("args")
    assert_equal 2, args.count("--insecure")
    assert_equal 2, args.count("--cacert")
    assert_equal "ca-bundle", pod.fetch("volumes").first.dig("configMap", "name")
  end

  def test_ingress_keeps_controller_specific_backend_annotations
    documents = resources(
      "tls.existingSecret=serving",
      "ingress.enabled=true",
      "ingress.host=api.example.test",
      'ingress.annotations.nginx\\.ingress\\.kubernetes\\.io/backend-protocol=HTTPS'
    )
    ingress = resource(documents, "Ingress", "demo-waarn")
    assert_equal "HTTPS", ingress.dig("metadata", "annotations", "nginx.ingress.kubernetes.io/backend-protocol")
    assert_equal "api", ingress.dig("spec", "rules").first.dig("http", "paths").first.dig("backend", "service", "port", "name")
  end

  def test_rejects_ambiguous_smoke_test_ca
    _, error, status = render("tls.existingSecret=serving", "tls.test.caSecret=ca", "tls.test.caConfigMap=ca")
    refute status.success?
    assert_includes error, "Set only one of tls.test.caSecret and tls.test.caConfigMap"
  end

  def test_distribution_tls_is_disabled_by_default
    documents = resources
    pod = workload(documents)
    container = pod.fetch("containers").first
    refute container.fetch("env").any? { |env| env["name"] == "ERL_FLAGS" }
    refute container.fetch("volumeMounts").any? { |mount| mount["name"] == "dist-tls" }
    refute pod.fetch("volumes").any? { |volume| volume["name"] == "dist-tls" }
  end

  def test_distribution_tls_configures_inet_tls_and_mounts_secret
    documents = resources(
      "cluster.distributionTls.enabled=true",
      "cluster.distributionTls.existingSecret=cluster-dist-tls"
    )
    pod = workload(documents)
    container = pod.fetch("containers").first
    env = container.fetch("env").each_with_object({}) { |item, result| result[item.fetch("name")] = item["value"] }
    expected_flags = [
      "-proto_dist inet_tls",
      "-ssl_dist_opt",
      "server_certfile /etc/waarn/dist-tls/tls.crt",
      "server_keyfile /etc/waarn/dist-tls/tls.key",
      "server_cacertfile /etc/waarn/dist-tls/ca.crt",
      "server_verify verify_peer",
      "server_fail_if_no_peer_cert true",
      "client_certfile /etc/waarn/dist-tls/tls.crt",
      "client_keyfile /etc/waarn/dist-tls/tls.key",
      "client_cacertfile /etc/waarn/dist-tls/ca.crt",
      "client_verify verify_peer"
    ].join(" ")
    assert_equal expected_flags, env["ERL_FLAGS"]

    mount = container.fetch("volumeMounts").find { |entry| entry["name"] == "dist-tls" }
    assert_equal "/etc/waarn/dist-tls", mount.fetch("mountPath")
    assert_equal true, mount.fetch("readOnly")

    volume = pod.fetch("volumes").find { |entry| entry["name"] == "dist-tls" }.fetch("secret")
    assert_equal "cluster-dist-tls", volume.fetch("secretName")
    assert_equal %w[tls.crt tls.key ca.crt], volume.fetch("items").map { |item| item.fetch("key") }
  end

  def test_distribution_tls_supports_custom_mount_path
    documents = resources(
      "cluster.distributionTls.enabled=true",
      "cluster.distributionTls.existingSecret=cluster-dist-tls",
      "cluster.distributionTls.mountPath=/var/run/dist-tls/"
    )
    pod = workload(documents)
    container = pod.fetch("containers").first
    env = container.fetch("env").each_with_object({}) { |item, result| result[item.fetch("name")] = item["value"] }
    assert_includes env["ERL_FLAGS"], "server_certfile /var/run/dist-tls/tls.crt"
    assert_includes env["ERL_FLAGS"], "client_cacertfile /var/run/dist-tls/ca.crt"

    mount = container.fetch("volumeMounts").find { |entry| entry["name"] == "dist-tls" }
    assert_equal "/var/run/dist-tls", mount.fetch("mountPath")
    assert_equal true, mount.fetch("readOnly")
  end

  def test_distribution_tls_requires_existing_secret
    _, error, status = render("cluster.distributionTls.enabled=true")
    refute status.success?
    assert_includes error, "Set cluster.distributionTls.existingSecret when cluster.distributionTls.enabled is true"
  end
end
