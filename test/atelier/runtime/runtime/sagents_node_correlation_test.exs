if Code.ensure_loaded?(Sagents.Agent) do
  defmodule Atelier.Runtime.SagentsNodeCorrelationTest do
    @moduledoc """
    A node's trace has to name the composition run and node it belongs to, or the run
    screen cannot gather its steps' traces. The runner threads those ids down as
    run opts (`composition_run_id`, `node_run_id`, `iteration`, `node_label`); the
    runtime is what stamps them onto the capture middleware.

    The regression these guard: a host that supplies its own capture middleware
    through `extra_middleware` — as the infra-build composition does — slipped past the
    injection, because a pre-built capture entry skips both `identify` and
    `ensure_capture`. Every node trace then landed with `composition_run_id` nil
    and no way back to its run. The runtime now stamps the fields onto every
    capture entry from the run's own opts, so a host cannot omit them.
    """

    use ExUnit.Case, async: true

    alias Atelier.Definition
    alias Atelier.Runtime.Sagents.Observability
    alias Atelier.Runtime.Sagents

    setup do
      Atelier.Observability.put_local(:capture, true)
      on_exit(&Atelier.Observability.reset_overrides/0)
      :ok
    end

    defp definition do
      Definition.new!(%{
        agent_key: "test-agent",
        system_prompt: "hi",
        model: %{"provider" => "grok", "model" => "grok-3"}
      })
    end

    # A model `build/2` stores but never calls, so assembling the middleware
    # needs no provider config and no key.
    defp dummy_model,
      do: LangChain.ChatModels.ChatOpenAI.new!(%{model: "gpt-4o", api_key: "x"})

    defp capture_config(agent) do
      Enum.find_value(agent.middleware, fn
        %{module: Observability, config: config} -> config
        _ -> nil
      end)
    end

    test "stamps the node ids onto a host-supplied capture middleware" do
      # The host builds its own capture entry, and does not set the node ids —
      # exactly what `AiTeammate.Agents.InfraBuild.composition_middleware/3` does.
      [{Observability, host_config}] =
        Atelier.Observability.middleware(
          agent_id: "a",
          agent_key: "k",
          kind: "infra_build:Step",
          mode: :execute
        )

      refute Keyword.get(host_config, :composition_run_id)

      {:ok, agent} =
        Sagents.build(definition(),
          chat_model: dummy_model(),
          middleware: [],
          replace_default_middleware: true,
          extra_middleware: [{Observability, host_config}],
          composition_run_id: "composition-run-1",
          node_run_id: "step-run-1",
          iteration: 3,
          node_label: "Step",
          mode: :integration,
          agent_id: "a"
        )

      config = capture_config(agent)
      assert config.composition_run_id == "composition-run-1"
      assert config.node_run_id == "step-run-1"
      assert config.iteration == 3
      assert config.node_label == "Step"
      # The host's own fields are left as it set them.
      assert config.kind == "infra_build:Step"
    end

    test "leaves the node ids nil when the run is not part of a composition" do
      [{Observability, host_config}] =
        Atelier.Observability.middleware(agent_id: "a", kind: "standalone", mode: :execute)

      {:ok, agent} =
        Sagents.build(definition(),
          chat_model: dummy_model(),
          middleware: [],
          replace_default_middleware: true,
          extra_middleware: [{Observability, host_config}],
          mode: :integration,
          agent_id: "a"
        )

      config = capture_config(agent)
      # No node opts in the run, so nothing is invented onto the trace.
      assert config.composition_run_id == nil
      assert config.node_run_id == nil
      assert config.iteration == nil
      assert config.kind == "standalone"
    end
  end
end
