spark_locals_without_parens = [
  audit_resource: 1,
  define_actions?: 1,
  key_max_length: 1,
  actor_id_field: 1,
  feature_flags_dashboard: 1,
  feature_flags_dashboard: 2
]

[
  import_deps: [:ash, :spark, :phoenix],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: spark_locals_without_parens,
  export: [locals_without_parens: spark_locals_without_parens]
]
