require "minitest/autorun"
require "open3"
require "yaml"

class HelmSetupTest < Minitest::Test
  CHART = File.expand_path("../waarn", __dir__)
  BASE_VALUES = %w[
    image.repository=waarn
    postgresql.enabled=false
    valkey.enabled=false
    database.existingSecret=db
    cache.existingSecret=cache
  ].freeze

  def render(*values, upgrade: false)
    command = [ENV.fetch("HELM", "helm"), "template", "demo", CHART, "--namespace", "prod"]
    command << "--is-upgrade" if upgrade
    (BASE_VALUES + values).each { |value| command.concat(["--set", value]) }
    output, error, status = Open3.capture3(*command)
    assert status.success?, error
    YAML.load_stream(output).compact
  end

  def jobs(documents)
    documents.select { |document| document["kind"] == "Job" }
  end

  def test_setup_is_disabled_by_default
    assert_empty jobs(render)
    assert_empty jobs(render(upgrade: true))
  end

  def test_install_uses_a_regular_job_so_the_database_can_be_created_first
    job = jobs(render("migrations.enabled=true")).fetch(0)
    assert_equal "demo-waarn-setup", job.dig("metadata", "name")
    refute job.dig("metadata").key?("annotations")
    pod = job.dig("spec", "template", "spec")
    container = pod.fetch("containers").first
    assert_equal ["/app/bin/waarn", "eval", "Waarn.Release.migrate()"], container.fetch("command")
    refute pod.key?("initContainers")
    assert_equal "setup", job.dig("spec", "template", "metadata", "labels", "app.kubernetes.io/component")
    env = container.fetch("env").find { |entry| entry["name"] == "DATABASE_URL" }
    assert_equal({"name" => "db", "key" => "DATABASE_URL"}, env.dig("valueFrom", "secretKeyRef"))
  end

  def test_upgrade_waits_for_a_pre_upgrade_hook_before_deploying
    job = jobs(render("migrations.enabled=true", upgrade: true)).fetch(0)
    assert_equal "demo-waarn-pre-upgrade", job.dig("metadata", "name")
    assert_equal "pre-upgrade", job.dig("metadata", "annotations", "helm.sh/hook")
    assert_equal "before-hook-creation,hook-succeeded", job.dig("metadata", "annotations", "helm.sh/hook-delete-policy")
    assert_equal "Waarn.Release.migrate()", job.dig("spec", "template", "spec", "containers").first.fetch("command").last
  end

  def test_bootstrap_runs_after_migrations_and_is_only_mounted_in_bootstrap_container
    job = jobs(render("migrations.enabled=true", "bootstrap.existingSecret=initial", upgrade: true)).fetch(0)
    pod = job.dig("spec", "template", "spec")
    migrate = pod.fetch("initContainers").first
    bootstrap = pod.fetch("containers").first
    assert_equal "Waarn.Release.migrate()", migrate.fetch("command").last
    assert_equal "Waarn.Bootstrap.run()", bootstrap.fetch("command").last
    refute migrate.fetch("volumeMounts").any? { |mount| mount["name"] == "bootstrap" }
    assert bootstrap.fetch("volumeMounts").any? { |mount| mount["name"] == "bootstrap" && mount["readOnly"] }
    assert_equal "initial", pod.fetch("volumes").find { |volume| volume["name"] == "bootstrap" }.dig("secret", "secretName")
  end

  def test_bootstrap_can_run_against_an_externally_migrated_database
    job = jobs(render("bootstrap.existingSecret=initial")).fetch(0)
    pod = job.dig("spec", "template", "spec")
    refute pod.key?("initContainers")
    assert_equal "Waarn.Bootstrap.run()", pod.fetch("containers").first.fetch("command").last
  end
end
