defmodule AshFeatureFlags.Core.FlagTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshFeatureFlags.{Flag, Rule}

  doctest AshFeatureFlags.Flag

  describe "new/1" do
    test "boolean defaults" do
      flag = Flag.new(key: "a")

      assert %Flag{
               key: "a",
               enabled: false,
               kind: :boolean,
               variants: %{"on" => true, "off" => false},
               default_variant: "on",
               off_variant: "off",
               rollout: nil,
               rules: [],
               salt: nil,
               tags: [],
               archived: false,
               version: 1,
               metadata: %{},
               source: :memory,
               updated_at: nil
             } = flag
    end

    test "atom and string keys build the same flag" do
      atoms = %{
        key: :theme,
        enabled: true,
        kind: :string,
        variants: %{a: "classic", b: "neo"},
        default_variant: :b,
        off_variant: "a",
        rollout: %{a: 25, b: 75},
        tags: [:ui, "beta"],
        salt: "s",
        version: 7,
        metadata: %{"owner" => "me"},
        source: :ash
      }

      strings = Map.new(atoms, fn {k, v} -> {Atom.to_string(k), v} end)
      assert Flag.new(atoms) == Flag.new(strings)

      flag = Flag.new(strings)
      assert flag.key == "theme"
      assert flag.variants == %{"a" => "classic", "b" => "neo"}
      assert flag.default_variant == "b"
      assert flag.rollout == %{"a" => 25, "b" => 75}
      assert flag.tags == ["ui", "beta"]
      assert flag.version == 7
      assert flag.source == :ash
    end

    test "non-boolean kinds default to the first variant in sorted order" do
      flag = Flag.new(key: "n", kind: :number, variants: %{"z" => 3, "b" => 2, "m" => 1})
      assert flag.default_variant == "b"
      assert flag.off_variant == "b"

      assert Flag.new(key: "s", kind: "string").variants == %{}
      assert Flag.new(key: "s", kind: "string").default_variant == nil

      assert Flag.new(key: "j", kind: :json, variants: [x: %{"a" => 1}]).variants == %{
               "x" => %{"a" => 1}
             }
    end

    test "boolean flags with custom variant names pick the true/false variants" do
      flag = Flag.new(key: "b", variants: %{"yes" => true, "no" => false})
      assert {flag.default_variant, flag.off_variant} == {"yes", "no"}
      assert Flag.validate(flag) == :ok

      odd = Flag.new(key: "b", variants: %{"x" => "not a boolean"})
      assert {odd.default_variant, odd.off_variant} == {"on", "off"}
      assert {:error, _} = Flag.validate(odd)
    end

    test "kind strings, unknown kinds and sources" do
      assert Flag.new(key: "k", kind: "number").kind == :number
      assert Flag.new(key: "k", kind: "nope").kind == :json
      assert Flag.new(key: "k", kind: 42).kind == :json
      assert Flag.new(key: "k", source: "ash").source == :ash

      assert Flag.new(key: "k", source: "never_an_existing_atom_#{System.unique_integer()}").source ==
               :unknown
    end

    test "nil fields fall back to defaults and enabled/archived must be exactly true" do
      flag =
        Flag.new(%{
          "key" => "k",
          "rules" => nil,
          "tags" => nil,
          "metadata" => nil,
          "version" => nil
        })

      assert {flag.rules, flag.tags, flag.metadata, flag.version} == {[], [], %{}, 1}
      refute Flag.new(key: "k", enabled: "true").enabled
      refute Flag.new(key: "k", archived: 1).archived
      assert Flag.new(key: "k", enabled: true, archived: true).archived
    end

    test "a single rule map is wrapped and rules are normalized" do
      flag = Flag.new(key: "k", rules: %{"variant" => "on", "conditions" => []})
      assert [%Rule{variant: "on"}] = flag.rules
    end

    test "updated_at accepts DateTime, NaiveDateTime and ISO-8601 strings" do
      dt = ~U[2026-01-02 03:04:05.000006Z]
      assert Flag.new(key: "k", updated_at: dt).updated_at == dt

      assert Flag.new(key: "k", updated_at: ~N[2026-01-02 03:04:05]).updated_at ==
               ~U[2026-01-02 03:04:05Z]

      assert Flag.new(key: "k", updated_at: "2026-01-02T03:04:05Z").updated_at ==
               ~U[2026-01-02 03:04:05Z]

      assert Flag.new(key: "k", updated_at: "2026-01-02T03:04:05").updated_at ==
               ~U[2026-01-02 03:04:05Z]

      assert Flag.new(key: "k", updated_at: "yesterday").updated_at == nil
    end

    test "invalid variants are kept so validate/1 can report them" do
      flag = Flag.new(key: "k", variants: "nope")
      assert flag.variants == "nope"
      assert flag.default_variant == nil
      assert {:error, errors} = Flag.validate(flag)
      assert {:variants, "must define at least one variant"} in errors
    end
  end

  describe "from_record/1" do
    test "reads resource-like records and skips nil, NotLoaded and ForbiddenField values" do
      record = %{
        key: "rec",
        enabled: false,
        kind: :string,
        variants: %{"a" => "x"},
        default_variant: "a",
        off_variant: "a",
        rules: [%{"variant" => "a", "conditions" => []}],
        description: %Ash.NotLoaded{field: :description},
        salt: %Ash.ForbiddenField{field: :salt},
        tags: nil,
        version: 4,
        updated_at: ~N[2026-05-01 10:00:00],
        unrelated: :ignored
      }

      flag = Flag.from_record(record)
      assert flag.source == :ash
      assert flag.enabled == false
      assert flag.description == nil
      assert flag.salt == nil
      assert flag.tags == []
      assert flag.version == 4
      assert [%Rule{variant: "a"}] = flag.rules
      assert flag.updated_at == ~U[2026-05-01 10:00:00Z]
    end

    test "with a DateTime or no updated_at" do
      assert Flag.from_record(%{key: "a", updated_at: ~U[2026-05-01 10:00:00Z]}).updated_at ==
               ~U[2026-05-01 10:00:00Z]

      assert Flag.from_record(%{key: "a"}).updated_at == nil
    end
  end

  describe "to_map/1" do
    test "is JSON-friendly" do
      flag =
        Flag.new(
          key: "k",
          enabled: true,
          rules: [
            %{id: "r", variant: "on", conditions: [%{attribute: "a", operator: :eq, values: [1]}]}
          ],
          updated_at: ~U[2026-01-01 00:00:00Z]
        )

      map = Flag.to_map(flag)
      assert map["kind"] == "boolean"
      assert map["source"] == "memory"
      assert map["updated_at"] == "2026-01-01T00:00:00Z"
      assert [%{"id" => "r", "conditions" => [%{"operator" => "eq"}]}] = map["rules"]
      assert {:ok, _} = Jason.encode(map)
      assert Flag.to_map(Flag.new(key: "x"))["updated_at"] == nil
    end

    property "new(to_map(flag)) round-trips" do
      check all(flag <- flag_generator()) do
        assert Flag.new(Flag.to_map(flag)) == flag
        # through JSON as well (what Redis/JSON caches and providers do)
        assert flag |> Flag.to_map() |> Jason.encode!() |> Jason.decode!() |> Flag.new() == flag
      end
    end
  end

  describe "validate/1" do
    test "a valid flag" do
      assert Flag.validate(Flag.new(key: "ok.key:1-a_b")) == :ok
    end

    test "key errors" do
      for key <- ["", "has space", "slash/no", "ümlaut"] do
        assert {:error, [key: _]} = Flag.validate(Flag.new(key: key)),
               "expected #{inspect(key)} to be invalid"
      end

      assert {:error, [key: _]} = Flag.validate(%{Flag.new(key: "x") | key: nil})
    end

    test "kind error (only reachable with a hand-built struct)" do
      assert {:error, errors} = Flag.validate(%{Flag.new(key: "x") | kind: :date})
      assert {:kind, "must be one of [:boolean, :string, :number, :json]"} in errors
    end

    test "variants, default and off variant errors" do
      assert {:error, errors} = Flag.validate(Flag.new(key: "x", kind: :string))
      assert {:variants, "must define at least one variant"} in errors
      assert {:default_variant, "must be one of the flag's variants"} in errors
      assert {:off_variant, "must be one of the flag's variants"} in errors

      flag = Flag.new(key: "x", default_variant: "nope", off_variant: "nada")
      assert {:error, [default_variant: _, off_variant: _]} = Flag.validate(flag)
    end

    test "variant values must match the kind" do
      flag = Flag.new(key: "x", kind: :number, variants: %{"b" => "two", "a" => 1, "c" => true})
      assert {:error, [variants: "values of b, c are not of kind number"]} = Flag.validate(flag)

      assert {:error, [variants: _]} =
               Flag.validate(Flag.new(key: "x", variants: %{"on" => 1, "off" => false}))

      assert {:error, [variants: _]} =
               Flag.validate(Flag.new(key: "x", kind: :string, variants: %{"a" => 1}))

      assert :ok =
               Flag.validate(
                 Flag.new(key: "x", kind: :json, variants: %{"a" => [1, %{"b" => nil}]})
               )
    end

    test "rollout errors" do
      base = [key: "x", enabled: true]

      assert {:error, [rollout: "weights must add up to 100"]} =
               Flag.validate(Flag.new(base ++ [rollout: %{"on" => 50}]))

      assert {:error, [rollout: "must map existing variants to non-negative numbers"]} =
               Flag.validate(Flag.new(base ++ [rollout: %{"on" => 50, "maybe" => 50}]))

      assert {:error, [rollout: "must map existing variants to non-negative numbers"]} =
               Flag.validate(Flag.new(base ++ [rollout: %{"on" => 150, "off" => -50}]))

      assert {:error, [rollout: "must map existing variants to non-negative numbers"]} =
               Flag.validate(Flag.new(base ++ [rollout: %{"on" => "50", "off" => 50}]))

      assert {:error, [rollout: "must be a map of variant => weight"]} =
               Flag.validate(Flag.new(base ++ [rollout: "half"]))

      assert :ok = Flag.validate(Flag.new(base ++ [rollout: %{"on" => 33.333, "off" => 66.667}]))
      assert :ok = Flag.validate(Flag.new(base ++ [rollout: %{"on" => 0, "off" => 100}]))
      assert Flag.new(base ++ [rollout: %{}]).rollout == nil
      assert Flag.new(base ++ [rollout: []]).rollout == nil
    end

    test "rule errors are numbered" do
      flag =
        Flag.new(
          key: "x",
          rules: [
            %{"variant" => "on"},
            %{"conditions" => []},
            %{"variant" => "nope"},
            %{"rollout" => %{"on" => 10}},
            %{
              "rollout" => %{"on" => 50, "off" => 50},
              "conditions" => [%{"attribute" => "a", "operator" => "bogus", "values" => [1]}]
            },
            %{"variant" => "on", "rollout" => %{"on" => 100}},
            %{"rollout" => "all"}
          ]
        )

      assert {:error, errors} = Flag.validate(flag)

      assert errors == [
               rules: "rule 2: must serve a variant or a rollout",
               rules: ~s(rule 3: serves unknown variant "nope"),
               rules: "rule 4: rollout weights must add up to 100",
               rules:
                 "rule 5: unknown operator, expected one of #{Enum.join(AshFeatureFlags.Condition.operators(), ", ")}",
               rules: "rule 6: cannot serve both a variant and a rollout",
               rules: "rule 7: rollout must be a map of variant => weight"
             ]
    end

    test "errors keep field order" do
      flag = %{Flag.new(key: "bad key", kind: :string) | rollout: "x"}
      assert {:error, errors} = Flag.validate(flag)

      assert Keyword.keys(errors) == [:key, :variants, :default_variant, :off_variant, :rollout]
    end
  end

  test "value_matches_kind?/2" do
    assert Flag.value_matches_kind?(:boolean, false)
    refute Flag.value_matches_kind?(:boolean, nil)
    assert Flag.value_matches_kind?(:number, 1.5)
    refute Flag.value_matches_kind?(:number, "1")
    assert Flag.value_matches_kind?(:string, "")
    assert Flag.value_matches_kind?(:json, nil)
    refute Flag.value_matches_kind?(:other, 1)
  end

  test "kinds/0, key_regex/0 and default_variants/1" do
    assert Flag.kinds() == [:boolean, :string, :number, :json]
    assert Regex.match?(Flag.key_regex(), "a.b:c-d_e")
    assert Flag.default_variants(:boolean) == %{"on" => true, "off" => false}
    assert Flag.default_variants(:json) == %{}
  end

  describe "fingerprint/1" do
    test "is stable and ignores bookkeeping fields" do
      flag = Flag.new(key: "k", enabled: true, variants: %{"on" => true, "off" => false})
      fp = Flag.fingerprint(flag)
      assert fp =~ ~r/^[0-9a-f]{64}$/
      assert Flag.fingerprint(flag) == fp

      bookkeeping = %{
        flag
        | version: 99,
          source: :ash,
          metadata: %{"x" => 1},
          updated_at: DateTime.utc_now()
      }

      assert Flag.fingerprint(bookkeeping) == fp
    end

    test "changes with anything that affects evaluation" do
      flag = Flag.new(key: "k", enabled: true)
      fp = Flag.fingerprint(flag)

      for changed <- [
            %{flag | enabled: false},
            %{flag | default_variant: "off"},
            %{flag | rollout: %{"on" => 50, "off" => 50}},
            %{flag | salt: "s"},
            %{flag | archived: true},
            %{flag | rules: [Rule.new(variant: "off")]},
            %{flag | variants: %{"on" => true, "off" => true}}
          ] do
        refute Flag.fingerprint(changed) == fp
      end
    end

    property "does not depend on map insertion order" do
      check all(
              pairs <-
                uniq_list_of(tuple({string(:alphanumeric, min_length: 1), integer()}),
                  uniq_fun: &elem(&1, 0),
                  min_length: 1,
                  max_length: 40
                )
            ) do
        forward = Flag.new(key: "k", kind: :number, variants: Map.new(pairs), metadata: %{})

        backward =
          Flag.new(key: "k", kind: :number, variants: pairs |> Enum.reverse() |> Map.new())

        json = Flag.new(key: "k", kind: :json, variants: %{"v" => Map.new(pairs)})

        json_rev =
          Flag.new(
            key: "k",
            kind: :json,
            variants: %{"v" => pairs |> Enum.reverse() |> Map.new()}
          )

        assert Flag.fingerprint(forward) == Flag.fingerprint(backward)
        assert Flag.fingerprint(json) == Flag.fingerprint(json_rev)
      end
    end
  end

  describe "normalize_weights/1" do
    test "stringifies keys, empties become nil, others pass through" do
      assert Flag.normalize_weights(nil) == nil
      assert Flag.normalize_weights(%{}) == nil
      assert Flag.normalize_weights([]) == nil
      assert Flag.normalize_weights(%{on: 10, off: 90}) == %{"on" => 10, "off" => 90}
      assert Flag.normalize_weights(on: 10, off: 90) == %{"on" => 10, "off" => 90}
      assert Flag.normalize_weights("x") == "x"
    end
  end

  describe "fetch_any/3" do
    test "prefers the atom key, then the string key, then the default" do
      assert Flag.fetch_any(%{"a" => 2, a: 1}, :a, 0) == 1
      assert Flag.fetch_any(%{"a" => 2}, :a, 0) == 2
      assert Flag.fetch_any(%{"a" => 2, a: nil}, :a, 0) == nil
      assert Flag.fetch_any(%{}, :a, 0) == 0
    end
  end

  # -- generators ---------------------------------------------------------------

  defp flag_generator do
    gen all(
          key <- string([?a..?z, ?0..?9, ?_, ?., ?:, ?-], min_length: 1, max_length: 20),
          kind <- member_of([:boolean, :string, :number, :json]),
          names <-
            uniq_list_of(string(:alphanumeric, min_length: 1, max_length: 6),
              min_length: 1,
              max_length: 4
            ),
          values <- list_of(value_for(kind), length: length(names)),
          enabled <- boolean(),
          archived <- boolean(),
          version <- positive_integer(),
          salt <- one_of([constant(nil), string(:alphanumeric)]),
          tags <- list_of(string(:alphanumeric), max_length: 3),
          rules <- list_of(rule_generator(names), max_length: 3),
          rollout? <- boolean(),
          updated_at <- one_of([constant(nil), integer(0..4_000_000_000)])
        ) do
      variants = Enum.zip(names, values) |> Map.new()
      [first | _] = Enum.sort(names)

      Flag.new(%{
        key: key,
        kind: kind,
        enabled: enabled,
        archived: archived,
        variants: variants,
        default_variant: first,
        off_variant: List.last(names),
        version: version,
        salt: salt,
        tags: tags,
        rules: rules,
        rollout: if(rollout?, do: %{first => 100}),
        metadata: %{"m" => key},
        source: :ash,
        updated_at: updated_at && DateTime.from_unix!(updated_at)
      })
    end
  end

  defp value_for(:boolean), do: boolean()
  defp value_for(:string), do: string(:printable, max_length: 8)
  defp value_for(:number), do: one_of([integer(), float(min: -1.0e6, max: 1.0e6)])

  defp value_for(:json),
    do:
      one_of([
        integer(),
        string(:alphanumeric),
        boolean(),
        constant(nil),
        list_of(integer(), max_length: 2)
      ])

  defp rule_generator(names) do
    gen all(
          id <- one_of([constant(nil), string(:alphanumeric, min_length: 1)]),
          match <- member_of(["all", "any"]),
          variant <- member_of(names),
          rollout? <- boolean(),
          conditions <- list_of(condition_generator(), max_length: 3)
        ) do
      base = %{
        "id" => id,
        "match" => match,
        "conditions" => conditions,
        "bucket_by" => "targeting_key"
      }

      if rollout?,
        do: Map.put(base, "rollout", %{variant => 100}),
        else: Map.put(base, "variant", variant)
    end
  end

  defp condition_generator do
    gen all(
          attribute <- string(:alphanumeric, min_length: 1),
          operator <- member_of(AshFeatureFlags.Condition.operators()),
          values <-
            list_of(one_of([integer(), string(:alphanumeric)]), min_length: 1, max_length: 3),
          negate <- boolean()
        ) do
      %{
        "attribute" => attribute,
        "operator" => Atom.to_string(operator),
        "values" => values,
        "negate" => negate
      }
    end
  end
end
