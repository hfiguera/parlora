defmodule Parlora.GeminiProtocolTest do
  use ExUnit.Case, async: true
  alias Parlora.{AudioFormat, ContextUpdate}
  alias Parlora.Providers.Gemini.{Calls, Protocol}

  test "setup defaults to Gemini 4 Live with MINIMAL thinking and uses nonblocking delegation" do
    assert {:ok, %{setup: setup}} = Protocol.start([api_key: "test"], %AudioFormat{})
    assert setup.model == "models/gemini-4-live"
    assert setup.generationConfig.thinkingConfig == %{thinkingLevel: "MINIMAL"}
    assert [%{functionDeclarations: [%{behavior: "NON_BLOCKING"}]}] = setup.tools
    assert setup.inputAudioTranscription == %{mode: "VERBATIM"}
    assert setup.outputAudioTranscription == %{}
    assert setup.realtimeInputConfig.automaticActivityDetection.disabled == false
    refute Map.has_key?(setup, :proactivity)
    assert Protocol.capabilities().context_update_kinds == [:speakable, :instruction]

    assert {:error, %{code: :invalid_argument}} =
             Protocol.start([api_key: "test", thinking_level: :low], %AudioFormat{})

    assert {:error, %{code: :invalid_argument}} =
             Protocol.start([api_key: "test", thinking_config: %{}], %AudioFormat{})

    assert {:error, %{code: :unsupported}} =
             Protocol.start(
               [api_key: "test", model: "gemini-3.8-live-extended-thinking"],
               %AudioFormat{}
             )

    assert {:error, _} = Protocol.start([], %AudioFormat{})

    assert {:error, %{code: :unsupported}} =
             Protocol.start([api_key: "test", model: "other"], %AudioFormat{})
  end

  test "Live 4 selects an extended preset with default or explicit MINIMAL thinking" do
    options = [api_key: "test", model: "gemini-4-live", voice: "en-us-advisor-1"]
    assert {:ok, %{setup: setup}} = Protocol.start(options, AudioFormat.pcmu())
    assert setup.model == "models/gemini-4-live"

    assert setup.generationConfig.speechConfig.voiceConfig.prebuiltVoiceConfig.voiceName ==
             "en-us-advisor-1"

    assert setup.generationConfig.thinkingConfig == %{thinkingLevel: "MINIMAL"}

    assert {:ok, %{setup: explicit}} =
             Protocol.start([thinking_level: :minimal] ++ options, %AudioFormat{})

    assert explicit.generationConfig.thinkingConfig == %{thinkingLevel: "MINIMAL"}

    for level <- [:low, :medium, :high, nil] do
      assert {:error, %{code: :invalid_argument}} =
               Protocol.start([thinking_level: level] ++ options, %AudioFormat{})
    end
  end

  test "standard turn completion reports idle while explicit background state takes precedence" do
    assert Protocol.events(%{"serverContent" => %{"turnComplete" => true}}) ==
             [:utterance_complete, {:activity, :idle}]

    assert Protocol.events(%{
             "serverContent" => %{"turnComplete" => true, "interactionStatus" => "IN_PROGRESS"}
           }) == [:utterance_complete, {:activity, :in_progress}]

    refute {:activity, :idle} in Protocol.events(%{
             "serverContent" => %{"generationComplete" => true}
           })
  end

  test "one message preserves interruption, both captions, multiple parts, activity and usage" do
    message = %{
      "serverContent" => %{
        "interrupted" => true,
        "inputTranscription" => %{"text" => "124"},
        "outputTranscription" => %{"text" => "Checking"},
        "modelTurn" => %{
          "parts" => [
            %{"inlineData" => %{"data" => "AA=="}},
            %{"text" => "private", "thought" => true},
            %{"inlineData" => %{"data" => "AQ=="}}
          ]
        },
        "turnComplete" => true,
        "interactionStatus" => "IN_PROGRESS"
      },
      "usageMetadata" => %{"totalTokenCount" => 42}
    }

    assert [
             :interrupted,
             {:transcript, caller},
             {:transcript, assistant},
             {:audio, _},
             {:audio, _},
             :utterance_complete,
             {:activity, :in_progress},
             {:usage, _}
           ] = Protocol.events(message)

    assert caller.speaker == :user and caller.start_ms == nil and caller.end_ms == nil
    assert assistant.delta == "Checking"
    refute inspect(Protocol.events(message)) =~ "private"

    assert Protocol.events(%{"toolCallCancellation" => %{"ids" => ["a", "b"]}}) == [
             {:cancel_call, "a"},
             {:cancel_call, "b"}
           ]
  end

  test "call records reject conflicts, enforce bounds, and close clarification calls once" do
    call = %{"id" => "one", "name" => Protocol.function(), "args" => %{"request" => "order 124"}}
    assert {:new, calls} = Calls.admit(Calls.new(1), call)
    assert {:duplicate, ^calls} = Calls.admit(calls, call)

    assert {:error, %{code: :invalid_argument}} =
             Calls.admit(calls, %{call | "args" => %{"request" => "order 123"}})

    assert {:error, %{code: :backpressure}} = Calls.admit(calls, %{call | "id" => "two"})

    assert {:ok, %{toolResponse: %{functionResponses: [response]}}, calls} =
             Calls.context(calls, "one", "Which order?")

    assert response.id == "one"
    assert response.scheduling == "WHEN_IDLE"
    refute Map.has_key?(response.response, :scheduling)

    assert {:ok, %{clientContent: %{turnComplete: true}}, ^calls} =
             Calls.context(calls, "one", "Order 124 arrives Friday")

    refute Calls.pending?(calls)
  end

  test "cancelled calls cannot receive late results and repeated cancellation is inert" do
    call = %{"id" => "one", "name" => Protocol.function(), "args" => %{"request" => "order 123"}}
    {:new, calls} = Calls.admit(Calls.new(4), call)
    assert {:cancelled, calls} = Calls.cancel(calls, "one")
    assert {:unchanged, ^calls} = Calls.cancel(calls, "one")
    assert {:error, _} = Calls.context(calls, "one", "Obsolete result")
    assert {:error, _} = Calls.complete(calls, "one", %{result: "obsolete"})
    assert {:error, _} = Calls.context(calls, "unknown", "Result")
  end

  test "associated work closes silently after submission without replaying speech or business work" do
    for delivery <- [nil, :pending, :accepted, :unconfirmed, :awaiting_provider, :unknown] do
      call = %{
        "id" => "late",
        "name" => Protocol.function(),
        "args" => %{"request" => "order 124"}
      }

      {:new, calls} = Calls.admit(Calls.new(4), call)

      outcome = %{
        status: :associated,
        result_delivery: delivery,
        result: "Order 124 is out for delivery."
      }

      assert {:ok, %{toolResponse: %{functionResponses: [response]}}, done} =
               Calls.complete(calls, "late", outcome)

      assert response.id == "late"
      assert response.scheduling == "SILENT"
      assert response.response == outcome
      refute Calls.pending?(done)
      assert {:error, _} = Calls.complete(done, "late", outcome)
    end
  end

  test "a rejected result and a new result still schedule an answer" do
    for outcome <- [
          %{status: :associated, result_delivery: :rejected, result: "Retry result"},
          %{result: "New result"}
        ] do
      call = %{
        "id" => "new",
        "name" => Protocol.function(),
        "args" => %{"request" => "order 124"}
      }

      {:new, calls} = Calls.admit(Calls.new(4), call)

      {:ok, %{toolResponse: %{functionResponses: [response]}}, _} =
        Calls.complete(calls, "new", outcome)

      assert response.scheduling == "WHEN_IDLE"
    end
  end

  test "superseded calls close silently without exposing internal control outcomes" do
    call = %{
      "id" => "obsolete",
      "name" => Protocol.function(),
      "args" => %{"request" => "Wednesday availability"}
    }

    {:new, calls} = Calls.admit(Calls.new(4), call)
    outcome = %{status: :superseded, instruction: "Do not announce the obsolete result."}

    assert {:ok, %{toolResponse: %{functionResponses: [response]}}, closed} =
             Calls.complete(calls, "obsolete", outcome)

    assert response.id == "obsolete"
    assert response.scheduling == "SILENT"
    assert response.response == %{}
    assert closed.records["obsolete"].status == :superseded
    refute Calls.pending?(closed)
    assert {:duplicate, ^closed} = Calls.admit(closed, call)
    assert {:unchanged, ^closed} = Calls.cancel(closed, "obsolete")
    assert {:error, _} = Calls.complete(closed, "obsolete", outcome)
    assert {:error, _} = Calls.context(closed, "obsolete", "Wednesday has an obsolete opening")
  end

  test "explicit 3.8 sessions retain their original setup and capabilities" do
    opts = [api_key: "test", model: "gemini-3.8-live"]
    assert {:ok, %{setup: setup}} = Protocol.start(opts, %AudioFormat{})
    assert setup.model == "models/gemini-3.8-live"
    refute Map.has_key?(setup.generationConfig, :thinkingConfig)
    assert Protocol.capabilities(setup.model).context_update_kinds == [:speakable]

    assert {:error, %{code: :invalid_argument}} =
             Protocol.start([thinking_level: :minimal] ++ opts, %AudioFormat{})

    update = %ContextUpdate{
      id: "one",
      kind: :instruction,
      content: "Speak",
      provider_generation: 0
    }

    assert {:error, %{code: :unsupported}} = Protocol.validate_update(update, 0, setup.model)

    assert {:error, %{code: :invalid_argument}} =
             Protocol.validate_update(%{update | kind: :speakable}, 1, setup.model)
  end
end
