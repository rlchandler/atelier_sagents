import Config

# What a host configures, for the host this suite pretends to be.
#
# Repeated in each repository rather than shared, because it *is* each
# repository's statement of the host it stands in for — and a config file cannot
# read one out of a dependency before that dependency has been compiled.
#
# Postgres credentials the way libpq reads them: PGUSER and PGPASSWORD, falling
# back to the local user, or a gitignored config/test_local.exs.
config :atelier, Atelier.TestRepo,
  username: System.get_env("PGUSER") || System.get_env("USER") || "postgres",
  password: System.get_env("PGPASSWORD", ""),
  hostname: System.get_env("PGHOST", "localhost"),
  database: "atelier_sagents_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2,
  # The migrations live with the test support, not in priv/, which ships.
  priv: "test/support/repo"

config :atelier, ecto_repos: [Atelier.TestRepo]

config :atelier,
  repo: Atelier.TestRepo,
  pubsub: Atelier.TestPubSub,
  providers: [
    grok: [
      module: LangChain.ChatModels.ChatOpenAI,
      api_key: {:system, "ATELIER_TEST_GROK_KEY"},
      endpoint: "https://api.x.ai/v1/chat/completions"
    ],
    anthropic: [
      module: LangChain.ChatModels.ChatAnthropic,
      api_key: {:system, "ATELIER_TEST_ANTHROPIC_KEY"}
    ],
    ollama: [module: LangChain.ChatModels.ChatOllamaAI]
  ],
  tools: [
    Atelier.Test.Tools.CodeScan,
    Atelier.Test.Tools.WriteTerraformFile,
    Atelier.Test.Tools.RunInfracost,
    Atelier.Test.Tools.RunOpentofu
  ],
  middleware: [
    OnboardingStructured: [
      module: Atelier.Test.Middleware.OnboardingStructured,
      description: "Reads the model's structured output and records the extracted field.",
      mutates_state: false,
      options: [
        %{"name" => "conversation_id", "type" => "string", "required" => true},
        %{"name" => "field", "type" => "string", "required" => true}
      ]
    ]
  ],
  assistant: [provider: "grok", model: "grok-4.3", temperature: 0.2],
  capture: false,
  sample_rate: 1.0,
  redact: true,
  retention_days: 7,
  correlation: [
    account_id: [type: :binary_id, label: "Account", filter: true, index: true],
    conversation_id: [type: :binary_id, label: "Conversation", filter: true, index: true],
    project_id: [type: :binary_id, label: "Project", filter: true],
    run_id: [type: :binary_id, label: "Run", filter: true, index: true],
    oban_job_id: [
      type: :integer,
      column_type: :bigint,
      label: "Job",
      filter: true,
      index: [where: "oban_job_id IS NOT NULL"]
    ]
  ]

config :logger, level: :warning

if File.exists?(Path.expand("test_local.exs", __DIR__)), do: import_config("test_local.exs")
