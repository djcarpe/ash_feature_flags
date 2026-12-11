import Config

config :ash,
  default_string_length_count: :codepoints,
  disable_async?: true,
  validate_domain_resource_inclusion?: false,
  validate_domain_config_inclusion?: false

config :logger, level: :warning

if File.exists?(Path.join(__DIR__, "#{config_env()}.exs")) do
  import_config "#{config_env()}.exs"
end
