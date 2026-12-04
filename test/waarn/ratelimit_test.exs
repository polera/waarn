defmodule Waarn.RateLimitTest do
  use ExUnit.Case, async: false

  alias Waarn.{Auth, RateLimit}

  @base_bucket 30_000_000
  @base_time @base_bucket * 60

  setup do
    Auth.reset()
    RateLimit.reset()

    on_exit(fn ->
      Auth.reset()
      RateLimit.reset()
    end)

    :ok
  end

  test "sliding window prevents 2x RPM burst across minute boundary" do
    subject = "key-rpm-boundary"

    for _ <- 1..10 do
      assert :ok = RateLimit.check_rpm(subject, 10, @base_time + 59)
    end

    assert {:error, {:rate_limited, :rpm, 60}} =
             RateLimit.check_rpm(subject, 10, @base_time + 60)
  end

  test "sliding window decays previous RPM bucket proportionally across the window" do
    subject = "key-rpm-decay"

    for _ <- 1..10 do
      assert :ok = RateLimit.check_rpm(subject, 10, @base_time + 59)
    end

    for _ <- 1..5 do
      assert :ok = RateLimit.check_rpm(subject, 10, @base_time + 90)
    end

    assert {:error, {:rate_limited, :rpm, 30}} =
             RateLimit.check_rpm(subject, 10, @base_time + 90)
  end

  test "sliding window strictly enforces limit of 1 across boundary using ceiling" do
    subject = "key-rpm-strict"

    assert :ok = RateLimit.check_rpm(subject, 1, @base_time + 59)

    assert {:error, {:rate_limited, :rpm, 59}} =
             RateLimit.check_rpm(subject, 1, @base_time + 61)

    assert :ok = RateLimit.check_rpm(subject, 1, @base_time + 180)
  end

  test "sliding window enforces TPM across minute boundary and decays over time" do
    principal = %{id: "key-tpm-1", team_id: nil, tpm_limit: 1000, rpm_limit: nil}

    assert :ok = RateLimit.record_tokens(principal, 1000, @base_time + 59)

    assert {:error, {:rate_limited, :tpm, 60}} =
             RateLimit.check_tpm(principal.id, 1000, @base_time + 60)

    assert :ok = RateLimit.check_tpm(principal.id, 1000, @base_time + 90)

    assert :ok = RateLimit.record_tokens(principal, 499, @base_time + 90)
    assert :ok = RateLimit.check_tpm(principal.id, 1000, @base_time + 90)

    assert :ok = RateLimit.record_tokens(principal, 1, @base_time + 90)

    assert {:error, {:rate_limited, :tpm, 30}} =
             RateLimit.check_tpm(principal.id, 1000, @base_time + 90)

    assert :ok = RateLimit.check_tpm(principal.id, 1000, @base_time + 120)
  end

  test "sliding window enforces login rate limit across minute boundary and isolates IPs" do
    ip = "203.0.113.10"
    other_ip = "203.0.113.11"

    for _ <- 1..10 do
      assert :ok = RateLimit.check_login_rate(ip, @base_time + 59)
    end

    assert {:error, {:rate_limited, :login, 60}} =
             RateLimit.check_login_rate(ip, @base_time + 60)

    assert :ok = RateLimit.check_login_rate(other_ip, @base_time + 60)

    decay_ip = "203.0.113.12"

    for _ <- 1..10 do
      assert :ok = RateLimit.check_login_rate(decay_ip, @base_time + 59)
    end

    for _ <- 1..5 do
      assert :ok = RateLimit.check_login_rate(decay_ip, @base_time + 90)
    end

    assert {:error, {:rate_limited, :login, 30}} =
             RateLimit.check_login_rate(decay_ip, @base_time + 90)
  end

  test "check_limits enforces team RPM and TPM across window boundary" do
    {:ok, team} =
      Auth.create_team(%{"name" => "sliding-team", "rpm_limit" => 4, "tpm_limit" => 500})

    {:ok, k1} = Auth.generate_key(%{"team_id" => team.id})
    {:ok, k2} = Auth.generate_key(%{"team_id" => team.id})

    assert :ok = RateLimit.check_limits(k1, @base_time + 59)
    assert :ok = RateLimit.check_limits(k2, @base_time + 59)
    assert :ok = RateLimit.check_limits(k1, @base_time + 59)
    assert :ok = RateLimit.check_limits(k2, @base_time + 59)

    assert {:error, {:rate_limited, :rpm, 60}} = RateLimit.check_limits(k1, @base_time + 60)

    assert :ok = RateLimit.record_tokens(k1, 500, @base_time + 180)
    assert {:error, {:rate_limited, :tpm, 60}} = RateLimit.check_limits(k2, @base_time + 240)
    assert :ok = RateLimit.check_limits(k2, @base_time + 270)

    assert :ok = RateLimit.check_limits(%{type: :master}, @base_time + 240)
    assert :ok = RateLimit.check_limits(nil, @base_time + 240)
  end

  test "sweep_expired retains buckets down to current_bucket - 2 and deletes older buckets" do
    subject = "sweep-subject"

    for offset <- [-3, -2, -1, 0] do
      assert :ok = RateLimit.check_rpm(subject, 100, (@base_bucket + offset) * 60 + 10)
    end

    assert :ok = RateLimit.sweep_expired(@base_bucket * 60 + 10)

    assert [] = :ets.lookup(:waarn_rate_limit, "rpm:#{subject}:#{@base_bucket - 3}")
    assert [{_, 1, _}] = :ets.lookup(:waarn_rate_limit, "rpm:#{subject}:#{@base_bucket - 2}")
    assert [{_, 1, _}] = :ets.lookup(:waarn_rate_limit, "rpm:#{subject}:#{@base_bucket - 1}")
    assert [{_, 1, _}] = :ets.lookup(:waarn_rate_limit, "rpm:#{subject}:#{@base_bucket}")
  end

  test "public API preserves default wall-clock arities" do
    principal = %{id: "wall-clock-key", team_id: nil, rpm_limit: 2, tpm_limit: 100}

    assert :ok = RateLimit.check_login_rate("198.51.100.1")
    assert :ok = RateLimit.check_rpm(principal.id, 2)
    assert :ok = RateLimit.check_tpm(principal.id, 100)
    assert :ok = RateLimit.record_tokens(principal, 50)
    assert :ok = RateLimit.check_limits(principal)
    assert {:error, {:rate_limited, :rpm, retry}} = RateLimit.check_limits(principal)
    assert retry in 1..60
    assert :ok = RateLimit.sweep_expired()
    assert :ok = RateLimit.reset()
  end
end
