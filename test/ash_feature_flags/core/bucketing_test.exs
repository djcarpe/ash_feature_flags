defmodule AshFeatureFlags.Core.BucketingTest do
  @moduledoc """
  Bucketing is part of the wire contract: the TypeScript client and any other
  SDK must put the same user in the same bucket. The vectors below are pinned;
  if one of these tests fails, the algorithm changed and every client breaks.

  Algorithm (see `AshFeatureFlags.Bucketing`):

      input  = UTF-8 bytes of salt <> "." <> value      (nil value => "")
      n      = first 4 bytes of sha256(input), unsigned big-endian
      bucket = n rem 100_000                             (0..99_999)

  Picking walks the variants sorted by name (byte order) and serves the first
  variant whose cumulative upper bound `sum(round(weight * 1000))` is greater
  than the bucket. Buckets left over by rounding go to the last variant with a
  positive weight.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshFeatureFlags.{Bucketing, Context, Evaluator, Flag}

  doctest AshFeatureFlags.Bucketing

  # {salt, value, bucket} -- cross-checked with Python's hashlib:
  #   int.from_bytes(hashlib.sha256(f"{salt}.{value}".encode()).digest()[:4], "big") % 100000
  @vectors [
    {"new-checkout", "user-1", 87_643},
    {"new-checkout", "user-2", 94_137},
    {"new-checkout", "", 94_758},
    {"", "", 86_730},
    {"salt", "42", 22_785},
    {"theme", "alice@example.com", 84_416},
    {"theme", "bob@example.com", 78_759},
    {"rollout.ä", "ünïcödé", 37_860},
    {"exp:1", "8f14e45f-ceea-467a-9575-6d1e7d1b8f2a", 420}
  ]

  describe "bucket/2" do
    test "pinned vectors (shared with other SDKs)" do
      for {salt, value, expected} <- @vectors do
        assert Bucketing.bucket(salt, value) == expected,
               "bucket(#{inspect(salt)}, #{inspect(value)})"
      end
    end

    test "nil value buckets like the empty string; non-strings use their string form" do
      assert Bucketing.bucket("new-checkout", nil) == 94_758
      assert Bucketing.bucket("salt", 42) == 22_785
      assert Bucketing.bucket("salt", :"42") == 22_785
      assert Bucketing.bucket(nil, "") == 86_730
      assert Bucketing.bucket("s", %{"a" => 1}) in 0..99_999
    end

    property "is deterministic and in range" do
      check all(salt <- string(:printable), value <- string(:printable)) do
        bucket = Bucketing.bucket(salt, value)
        assert bucket in 0..99_999
        assert Bucketing.bucket(salt, value) == bucket
      end
    end

    property "is independent across salts (flags)" do
      check all(
              salt_a <- string(:alphanumeric, min_length: 1),
              salt_b <- string(:alphanumeric, min_length: 1),
              salt_a != salt_b,
              max_runs: 20
            ) do
        keys = for i <- 1..2_000, do: "user-#{i}"
        a = Enum.map(keys, &(Bucketing.bucket(salt_a, &1) < 50_000))
        b = Enum.map(keys, &(Bucketing.bucket(salt_b, &1) < 50_000))
        both = Enum.zip(a, b) |> Enum.count(fn {x, y} -> x and y end)
        # independent halves overlap on ~25% of users (500 of 2000); allow wide tolerance
        assert both in 380..620,
               "overlap #{both} suggests correlated buckets for #{salt_a} / #{salt_b}"
      end
    end
  end

  describe "pick/2" do
    test "boundaries" do
      weights = %{"treatment" => 50, "control" => 50}
      assert Bucketing.pick(weights, 0) == "control"
      assert Bucketing.pick(weights, 49_999) == "control"
      assert Bucketing.pick(weights, 50_000) == "treatment"
      assert Bucketing.pick(weights, 99_999) == "treatment"

      three = %{"c" => 33.334, "a" => 33.333, "b" => 33.333}

      assert Enum.map([0, 33_332, 33_333, 66_665, 66_666, 99_999], &Bucketing.pick(three, &1)) ==
               ~w(a a b b c c)
    end

    test "weights of 0 and 100" do
      for bucket <- [0, 1, 50_000, 99_999] do
        assert Bucketing.pick(%{"on" => 100, "off" => 0}, bucket) == "on"
        assert Bucketing.pick(%{"on" => 0, "off" => 100}, bucket) == "off"
        assert Bucketing.pick(%{"a" => 0, "b" => 100, "c" => 0}, bucket) == "b"
      end
    end

    test "rounding gaps go to the last variant with a positive weight, never to a 0 weight" do
      # 50.0004 -> 50000, 49.9991 -> 49999: bucket 99_999 is uncovered
      weights = %{"a" => 50.0004, "b" => 49.9991, "z" => 0}
      assert Bucketing.pick(weights, 99_999) == "b"
      assert Bucketing.pick(%{"a" => 33.3333, "b" => 33.3333, "c" => 33.3333}, 99_999) == "c"
    end

    test "degenerate weights" do
      assert Bucketing.pick(%{}, 10) == nil
      assert Bucketing.pick(%{"a" => 0, "b" => 0}, 10) == "b"
    end

    property "does not depend on the order variants are given in" do
      check all(
              names <-
                uniq_list_of(string(:alphanumeric, min_length: 1), min_length: 1, max_length: 6),
              raw <- list_of(integer(0..100), length: length(names)),
              bucket <- integer(0..99_999)
            ) do
        weights = Enum.zip(names, raw)
        forward = Map.new(weights)
        backward = weights |> Enum.reverse() |> Map.new()
        assert Bucketing.pick(forward, bucket) == Bucketing.pick(backward, bucket)
        assert Bucketing.pick(forward, bucket) == Bucketing.pick(Enum.shuffle(weights), bucket)
      end
    end

    property "every bucket maps to a variant with a positive weight when weights sum to 100" do
      check all(
              split <- integer(0..100),
              bucket <- integer(0..99_999)
            ) do
        variant = Bucketing.pick(%{"a" => split, "b" => 100 - split}, bucket)
        assert variant == if(bucket < split * 1000, do: "a", else: "b")
      end
    end
  end

  describe "distribution" do
    property "rollout percentages hold within tolerance over 20k keys" do
      check all(
              salt <- string(:alphanumeric, min_length: 1, max_length: 12),
              split <- integer(1..99),
              max_runs: 10
            ) do
        flag =
          Flag.new(
            key: "dist",
            enabled: true,
            salt: salt,
            rollout: %{"on" => split, "off" => 100 - split}
          )

        n = 20_000

        on =
          Enum.count(1..n, fn i ->
            Evaluator.evaluate(flag, Context.new(targeting_key: "key-#{i}")).variant == "on"
          end)

        expected = n * split / 100
        # 5 standard deviations of a binomial(n, p)
        sigma = :math.sqrt(n * split / 100 * (1 - split / 100))
        assert abs(on - expected) < 5 * sigma, "#{on} of #{n} served 'on' for a #{split}% rollout"
      end
    end

    test "chi-square over 10 equal buckets is within the 99.9% bound" do
      counts =
        Enum.reduce(1..20_000, %{}, fn i, acc ->
          Map.update(acc, div(Bucketing.bucket("chi", "u#{i}"), 10_000), 1, &(&1 + 1))
        end)

      expected = 2_000
      chi2 = counts |> Map.values() |> Enum.map(&((&1 - expected) ** 2 / expected)) |> Enum.sum()
      # 9 degrees of freedom: p = 0.001 at 27.88
      assert chi2 < 27.88, "chi-square #{chi2}"
    end
  end
end
