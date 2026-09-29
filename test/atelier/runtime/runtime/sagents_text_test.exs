if Code.ensure_loaded?(Sagents.Agent) do
  defmodule Atelier.Runtime.SagentsTextTest do
    @moduledoc """
    A tool that fails answers with a list of content parts, and a run that
    records it must not fall over turning that into text.
    """

    use ExUnit.Case, async: true

    alias Atelier.Runtime.Sagents
    alias LangChain.Message.ContentPart

    test "content as a string, as parts, as nothing" do
      assert Sagents.text_of("plain") == "plain"
      assert Sagents.text_of(nil) == ""

      parts = [
        ContentPart.text!("Error running infracost: not a directory: /tmp/x"),
        ContentPart.text!("second line")
      ]

      assert Sagents.text_of(parts) ==
               "Error running infracost: not a directory: /tmp/x\nsecond line"

      assert Sagents.text_of(ContentPart.text!("one")) == "one"
    end

    test "a reasoning model's thinking is not part of what it said" do
      # Grok answers with a thinking part before its text. Joining every part
      # handed the next chain step the model's notes to itself, and showed a
      # greeting that began with a restatement of the prompt.
      parts = [
        ContentPart.new!(%{type: :thinking, content: "I will greet them."}),
        ContentPart.text!("Hello!")
      ]

      assert Sagents.text_of(parts) == "Hello!"
      assert Sagents.text_of(ContentPart.new!(%{type: :thinking, content: "notes"})) == ""
    end
  end
end
