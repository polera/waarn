defmodule Waarn.LoggingTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  require Logger

  setup do
    level = Logger.level()
    config_path = Application.get_env(:waarn, :config_path)
    env_level = System.get_env("WAARN_LOG_LEVEL")
    interpolated_level = System.get_env("WAARN_TEST_LOG_LEVEL")

    path =
      Path.join(System.tmp_dir!(), "waarn-logging-#{System.unique_integer([:positive])}.yaml")

    Application.put_env(:waarn, :config_path, path)
    System.delete_env("WAARN_LOG_LEVEL")
    System.delete_env("WAARN_TEST_LOG_LEVEL")

    on_exit(fn ->
      Logger.configure(level: level)
      Application.put_env(:waarn, :config_path, config_path)
      restore_env("WAARN_LOG_LEVEL", env_level)
      restore_env("WAARN_TEST_LOG_LEVEL", interpolated_level)
      File.rm(path)
    end)

    %{path: path}
  end

  test "YAML log level controls emitted logs", %{path: path} do
    File.write!(path, "log_level: error\n")

    assert :ok = Waarn.Config.configure_logging()
    assert Logger.level() == :error

    logs =
      capture_log(fn ->
        Logger.warning("filtered warning")
        Logger.error("visible error")
      end)

    refute logs =~ "filtered warning"
    assert logs =~ "visible error"
  end

  test "environment overrides YAML and accepts case-insensitive levels", %{path: path} do
    File.write!(path, "log_level: error\n")
    System.put_env("WAARN_LOG_LEVEL", " DEBUG ")

    assert :ok = Waarn.Config.configure_logging()
    assert Logger.level() == :debug
  end

  test "empty environment override falls back to interpolated YAML", %{path: path} do
    File.write!(path, "log_level: ${WAARN_TEST_LOG_LEVEL}\n")
    System.put_env("WAARN_LOG_LEVEL", "")
    System.put_env("WAARN_TEST_LOG_LEVEL", "warn")

    assert :ok = Waarn.Config.configure_logging()
    assert Logger.level() == :warning
  end

  test "missing configuration preserves the existing logger level", %{path: path} do
    Logger.configure(level: :notice)
    assert :ok = Waarn.Config.configure_logging()
    assert Logger.level() == :notice

    File.write!(path, "model_list: []\n")
    assert :ok = Waarn.Config.configure_logging()
    assert Logger.level() == :notice
  end

  test "invalid values fail with their source and do not change the logger level", %{path: path} do
    Logger.configure(level: :warning)
    File.write!(path, "log_level: verbose\n")

    assert_raise ArgumentError, ~r/invalid log_level in waarn configuration: "verbose"/, fn ->
      Waarn.Config.configure_logging()
    end

    System.put_env("WAARN_LOG_LEVEL", "invalid")

    assert_raise ArgumentError, ~r/invalid WAARN_LOG_LEVEL: "invalid"/, fn ->
      Waarn.Config.configure_logging()
    end

    assert Logger.level() == :warning
  end

  test "invalid YAML values are rejected and a valid environment override takes precedence", %{
    path: path
  } do
    File.write!(path, "log_level: false\n")

    assert_raise ArgumentError, ~r/invalid log_level in waarn configuration: false/, fn ->
      Waarn.Config.configure_logging()
    end

    System.put_env("WAARN_LOG_LEVEL", "none")
    assert :ok = Waarn.Config.configure_logging()
    assert Logger.level() == :none
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
