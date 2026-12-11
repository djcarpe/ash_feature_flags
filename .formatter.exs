spark_locals_without_parens = [
  key_attribute: 1, flag_resource: 1, audit_resource: 1, instance: 1, default_value_type: 1,
  manage_actions?: 1, inject_actions?: 1, evaluation_calculation?: 1,
  feature_flags_dashboard: 1, feature_flags_dashboard: 2
]

[
  import_deps: [:ash, :spark, :phoenix],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: spark_locals_without_parens,
  export: [locals_without_parens: spark_locals_without_parens]
]
