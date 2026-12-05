# Atelier.Sagents

**The [Sagents](https://hex.pm/packages/sagents) runtime adapter for Atelier.**
It turns a stored Atelier agent definition into a Sagents agent: it fills the
prompt, binds its tools to your modules, maps its middleware, and captures what
the agent did as a trace.

It is part of [Atelier](https://github.com/rlchandler/atelier), a library for
versioned agent definitions in Elixir: edit a prompt, test it, review the
change, publish it without a deploy and roll it back. **If you are new to
Atelier, start with the [main README](https://github.com/rlchandler/atelier#readme).**

> **Status: pre-release.** Not on Hex yet. Install from git.

## What it does

Atelier stores what an agent *is*. A runtime adapter is what turns that into
something that runs in a particular framework. There is one adapter per
framework, and this one is for Sagents. (To run LangChain chains directly, use
[`atelier_langchain`](https://github.com/rlchandler/atelier_langchain).)

- It implements `Atelier.Runtime`: building agents, running them, the middleware
  catalog the publish gate checks, and where trace capture hooks in. It passes
  `Atelier.Test.RuntimeConformance`, the suite every adapter must pass.
- `Atelier.Runtime.Sagents.Observability` is the telemetry hook that turns a run
  into a stored trace.
- Sagents is built on LangChain, so its messages *are* LangChain messages. This
  package uses `atelier_langchain`'s conversion to the trace format rather than
  keeping a second one.
- It builds against `atelier_runner`, not `atelier`, so a sandbox with no
  database can install just the runner and this adapter.

## Installation

```elixir
# mix.exs
def deps do
  [
    {:atelier, github: "rlchandler/atelier"},
    {:atelier_sagents, github: "rlchandler/atelier_sagents"}
  ]
end
```

Requires Elixir 1.15 or later. This brings `sagents` (0.7) and `atelier_langchain`
with it. Follow the main README's
[installation steps](https://github.com/rlchandler/atelier#installation) for the
rest of the setup (repo, migrations, supervision tree).

## Usage

Select the adapter in config. Atelier calls it for you:

```elixir
# config/config.exs
config :atelier,
  repo: MyApp.Repo,
  pubsub: MyApp.PubSub,
  runtime: Atelier.Runtime.Sagents,
  providers: [
    anthropic: [
      module: LangChain.ChatModels.ChatAnthropic,
      api_key: {:system, "ANTHROPIC_API_KEY"}
    ]
  ],
  tools: [MyApp.Tools.Weather]
```

Build the live version of an agent by key, and run it with Sagents as usual.
This is from the
[`hello_agent`](https://github.com/rlchandler/atelier_examples/tree/main/hello_agent)
example:

```elixir
{:ok, agent} =
  Atelier.build_agent("hello",
    agent_id: conversation_id,
    context: %{"name" => "Ada"},
    # the framework's default kit (todo list, virtual filesystem, subagents)
    # is not needed for a greeter
    replace_default_middleware: true
  )

state = Sagents.State.new!(%{messages: [LangChain.Message.new_user!("Hi!")]})

# collect_callbacks/1 lets middleware, including Atelier's trace capture, see
# each model call. Without it the trace is empty.
Sagents.Agent.execute(agent, state,
  callbacks: Sagents.Middleware.collect_callbacks(agent.middleware)
)
```

Every example in [atelier_examples](https://github.com/rlchandler/atelier_examples)
runs on this adapter.

## Contributing

Contributions are welcome. For anything larger than a small fix, please open an
issue first.

The suite uses `atelier` as a test dependency and needs Postgres. It connects as
`PGUSER`/`PGPASSWORD`/`PGHOST`, falling back to your local user.

```bash
git clone https://github.com/rlchandler/atelier_sagents.git
cd atelier_sagents
mix setup       # deps.get, and create the test database
mix test
mix precommit   # what CI runs: warnings as errors, formatting, tests
```

The toolchain is pinned in `.tool-versions` (Elixir 1.19.2 on OTP 28.2). To test
against local checkouts of the other Atelier packages, clone them side by side
and set `ATELIER_DEPS=path`. CI checks out sibling branches with the same name
as yours. See [Contributing](https://github.com/rlchandler/atelier#contributing)
in the main README for the full workflow.

## License

Licensed under the [Apache License, Version 2.0](https://github.com/rlchandler/atelier_sagents/blob/main/LICENSE).

Unless you explicitly state otherwise, any contribution you intentionally submit
for inclusion in this work is licensed as above, without any additional terms or
conditions.
