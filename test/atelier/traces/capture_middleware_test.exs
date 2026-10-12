if Code.ensure_loaded?(Sagents.State) do
  defmodule Atelier.Traces.CaptureMiddlewareTest do
    @moduledoc """
    Delegation is detected from structure, never inferred, and never written
    back to agent state.
    """

    use ExUnit.Case, async: true

    alias Atelier.Runtime.Sagents.Observability, as: Capture
    alias Sagents.State

    defp state(agent_id), do: State.new!(%{agent_id: agent_id, metadata: %{}})

    describe "a failed model call's description" do
      test "carries what the provider answered" do
        error = %LangChain.LangChainError{
          message: "Unexpected response",
          original: %{"code" => "invalid-argument", "error" => "Duplicate function definition"}
        }

        assert Capture.describe_error(error) ==
                 ~s(Unexpected response — "Duplicate function definition")
      end

      test "carries a transport failure, which is a struct and not a body" do
        error = %LangChain.LangChainError{
          message: "Request failed",
          original: %Req.TransportError{reason: :timeout}
        }

        assert Capture.describe_error(error) == "Request failed — timeout"
      end
    end

    test "a top-level agent is not delegated work" do
      refute Capture.delegated?(state("agent-1"), %{agent_id: "agent-1"})
    end

    test "a sub-agent is, because it runs inherited middleware against its own state" do
      assert Capture.delegated?(state("subagent-abc"), %{agent_id: "agent-1"})
    end

    test "is not confused by a missing agent id on either side" do
      refute Capture.delegated?(state(nil), %{agent_id: "agent-1"})
      refute Capture.delegated?(state("agent-1"), %{agent_id: nil})
    end

    test "it never writes to agent state" do
      before = state("agent-1")
      refute Capture.delegated?(before, %{agent_id: "agent-1"})
      assert before.metadata == %{}
    end

    test "the middleware entry is empty with capture off, and present with it on" do
      Atelier.Observability.reset_overrides()
      assert Atelier.Observability.middleware(agent_id: "a", kind: "k") == []

      Atelier.Observability.put_local(:capture, true)
      assert [{Capture, opts}] = Atelier.Observability.middleware(agent_id: "a", kind: "k")
      assert opts[:agent_id] == "a"
      Atelier.Observability.reset_overrides()
    end
  end
end
