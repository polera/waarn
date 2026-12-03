require "minitest/autorun"
require "open3"
require "yaml"

class HelmIdentityTest < Minitest::Test
  CHART = File.expand_path("../waarn", __dir__)
  BASE_VALUES = %w[
    image.repository=waarn
    postgresql.enabled=false
    valkey.enabled=false
    database.existingSecret=db
    cache.existingSecret=cache
  ].freeze

  def render(*values)
    command = [ENV.fetch("HELM", "helm"), "template", "demo", CHART, "--namespace", "prod"]
    (BASE_VALUES + values).each { |value| command.concat(["--set", value]) }
    output, error, status = Open3.capture3(*command)
    assert status.success?, error
    YAML.load_stream(output).compact
  end

  def deployment(documents)
    documents.find { |document| document["kind"] == "Deployment" }
  end

  def service_accounts(documents)
    documents.select { |document| document["kind"] == "ServiceAccount" }
  end

  def test_service_account_is_disabled_and_unmounted_by_default
    documents = render
    assert_empty service_accounts(documents)

    pod_spec = deployment(documents).dig("spec", "template", "spec")
    refute pod_spec.key?("serviceAccountName")
    assert_equal false, pod_spec["automountServiceAccountToken"]

    env_names = pod_spec["containers"].fetch(0)["env"].map { |entry| entry["name"] }
    refute_includes env_names, "WAARN_AWS_IAM_AUTH"
    refute_includes env_names, "WAARN_GCP_WIF_AUTH"
  end

  def test_enables_cloud_auth_env_vars_only_when_configured
    documents = render("cloudAuth.awsIam=true", "cloudAuth.gcpWif=true")
    env = deployment(documents).dig("spec", "template", "spec", "containers").fetch(0)["env"]

    assert_equal "true", env.find { |entry| entry["name"] == "WAARN_AWS_IAM_AUTH" }&.fetch("value")
    assert_equal "true", env.find { |entry| entry["name"] == "WAARN_GCP_WIF_AUTH" }&.fetch("value")
  end

  def test_creates_annotated_service_account_for_irsa_or_gke_wif
    documents = render(
      "serviceAccount.create=true",
      "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn=arn:aws:iam::123456789012:role/waarn-bedrock",
      "serviceAccount.annotations.iam\\.gke\\.io/gcp-service-account=waarn@demo-proj.iam.gserviceaccount.com"
    )

    sa = service_accounts(documents).fetch(0)
    assert_equal "demo-waarn", sa.dig("metadata", "name")
    assert_equal false, sa["automountServiceAccountToken"]
    assert_equal(
      "arn:aws:iam::123456789012:role/waarn-bedrock",
      sa.dig("metadata", "annotations", "eks.amazonaws.com/role-arn")
    )
    assert_equal(
      "waarn@demo-proj.iam.gserviceaccount.com",
      sa.dig("metadata", "annotations", "iam.gke.io/gcp-service-account")
    )

    pod_spec = deployment(documents).dig("spec", "template", "spec")
    assert_equal "demo-waarn", pod_spec["serviceAccountName"]
    assert_equal false, pod_spec["automountServiceAccountToken"]
  end

  def test_uses_existing_service_account_and_optional_token_automount
    documents = render(
      "serviceAccount.create=false",
      "serviceAccount.name=workload-identity-sa",
      "serviceAccount.automountServiceAccountToken=true"
    )

    assert_empty service_accounts(documents)

    pod_spec = deployment(documents).dig("spec", "template", "spec")
    assert_equal "workload-identity-sa", pod_spec["serviceAccountName"]
    assert_equal true, pod_spec["automountServiceAccountToken"]
  end

  def test_renders_extra_volumes_and_mounts_for_wif_credentials
    documents = render(
      "extraVolumes[0].name=gcp-wif",
      "extraVolumes[0].configMap.name=gcp-wif-config",
      "extraVolumeMounts[0].name=gcp-wif",
      "extraVolumeMounts[0].mountPath=/secrets/gcp",
      "extraVolumeMounts[0].readOnly=true"
    )

    pod_spec = deployment(documents).dig("spec", "template", "spec")
    volume = pod_spec["volumes"].find { |entry| entry["name"] == "gcp-wif" }
    assert_equal "gcp-wif-config", volume.dig("configMap", "name")

    container = pod_spec["containers"].fetch(0)
    mount = container["volumeMounts"].find { |entry| entry["name"] == "gcp-wif" }
    assert_equal "/secrets/gcp", mount["mountPath"]
    assert_equal true, mount["readOnly"]
  end
end
