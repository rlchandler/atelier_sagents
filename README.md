# Atelier.Sagents

The [Sagents](https://hex.pm/packages/sagents) runtime adapter: builds an agent
from a definition, runs it, maps its middleware, and captures what it did.

Part of [Atelier](https://github.com/rlchandler/atelier). Start there.

## What it is

One package per agent framework, and this is the one for Sagents. A host picks
its adapter in config and never calls it:

```elixir
config :atelier, runtime: Atelier.Runtime.Sagents
```

It implements `Atelier.Runtime` — build, run, the middleware catalog the publish
gate reads, and where capture hooks in — and passes
`Atelier.Test.RuntimeConformance`, the suite every adapter has to pass.

`Atelier.Runtime.Sagents.Observability` is the other name here: the telemetry
hook that turns a run into a stored trace.

Sagents is a layer on LangChain, so its messages *are* LangChain messages. The
conversion between those and the stored trace format is one thing rather than
two that have to agree, so this package depends on `atelier_langchain` and lets
it own that.

## Where it runs

It builds against `atelier_runner` — the part of Atelier that runs agents —
not against `atelier`, so a sandbox with no database installs the adapter and
the runner and nothing else. See
[`docs/remote-runner.md`](https://github.com/rlchandler/atelier/blob/main/docs/remote-runner.md).

## Install

```elixir
{:atelier_sagents, github: "rlchandler/atelier_sagents"}
```

Not on Hex yet.

## License

Apache-2.0.
