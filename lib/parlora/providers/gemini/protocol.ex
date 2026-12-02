defmodule Parlora.Providers.Gemini.Protocol do
  @moduledoc false
  alias Parlora.{AudioFormat, ContextUpdate, Error}
  alias Parlora.Provider.Capabilities
  alias Parlora.Provider.History
  alias Parlora.Providers.Gemini.Options

  @default_model "gemini-3.8-live"
  @live4 "models/gemini-4-live"
  @function "delegate_to_backend"

  def default_model, do: @default_model

  def capabilities(model \\ "models/" <> @default_model) do
    %Capabilities{
      audio_formats: [%AudioFormat{}, AudioFormat.pcmu()],
      full_duplex?: true,
      transcripts: [:user, :assistant],
      delegation_modes: [:client],
      context_update_kinds: context_kinds(model),
      input_mute?: true,
      usage?: true
    }
  end

  defp context_kinds(@live4), do: [:speakable, :instruction]
  defp context_kinds(_model), do: [:speakable]

  def start(options, format) do
    with {:ok, native} <- Options.resolve(options),
         {:ok, model} <- model(options) do
      if Keyword.get(options, :response_timeout_ms, 12_000) in 1..60_000,
        do: configure(options, format, native, model),
        else: Error.tuple(:invalid_argument, "response_timeout_ms must be between 1 and 60000")
    end
  end

  defp configure(options, format, native, model) do
    key = Keyword.get(options, :api_key)
    version = Keyword.get(options, :api_version, :v1beta)
    instructions = Keyword.get(options, :instructions, "Keep replies brief.")
    voice = Keyword.get(options, :voice, "Puck")
    history = Keyword.get(options, :history, [])

    cond do
      not nonempty_string?(key) ->
        Error.tuple(:invalid_argument, "An explicit nonempty api_key is required")

      version not in [:v1beta, :v1alpha] ->
        Error.tuple(:invalid_argument, "Invalid api_version")

      not AudioFormat.supported?(format) ->
        Error.tuple(:unsupported, "Gemini requires mono PCM16LE/24 kHz or mu-law/8 kHz")

      not valid_context?(instructions, voice, history) ->
        Error.tuple(:invalid_argument, "Invalid instructions, voice, or text history")

      true ->
        config = setup(model, instructions, voice, history, native)

        if options[:thinking_level] == :minimal do
          {:ok,
           put_in(config.setup.generationConfig[:thinkingConfig], %{thinkingLevel: "MINIMAL"})}
        else
          {:ok, config}
        end
    end
  end

  defp model(options) do
    model = Keyword.get(options, :model, @default_model)

    cond do
      model not in [@default_model, "gemini-4-live"] ->
        Error.tuple(:unsupported, "Expected gemini-3.8-live or gemini-4-live")

      Keyword.has_key?(options, :thinking_config) or
          (Keyword.has_key?(options, :thinking_level) and
             (model != "gemini-4-live" or options[:thinking_level] != :minimal)) ->
        Error.tuple(:invalid_argument, "Only Gemini 4 Live supports thinking_level: :minimal")

      true ->
        {:ok, model}
    end
  end

  def function, do: @function

  defp nonempty_string?(value), do: is_binary(value) and value != ""

  defp valid_context?(instructions, voice, history),
    do: is_binary(instructions) and is_binary(voice) and History.valid?(history)

  def path(version),
    do: "/ws/google.ai.generativelanguage.#{version}.GenerativeService.BidiGenerateContent"

  def audio(pcm, rate),
    do: %{
      realtimeInput: %{audio: %{mimeType: "audio/pcm;rate=#{rate}", data: Base.encode64(pcm)}}
    }

  def text(content) do
    %{
      clientContent: %{
        turns: [%{role: "user", parts: [%{text: "Application update: " <> content}]}],
        turnComplete: true
      }
    }
  end

  def tool_result(id, content, scheduling \\ "WHEN_IDLE") do
    %{
      toolResponse: %{
        functionResponses: [
          %{id: id, name: @function, response: content, scheduling: scheduling}
        ]
      }
    }
  end

  def user_activity(:start), do: %{realtimeInput: %{activityStart: %{}}}
  def user_activity(:end), do: %{realtimeInput: %{activityEnd: %{}}}

  def validate_update(update, generation, model \\ "models/" <> @default_model)

  def validate_update(%ContextUpdate{} = update, generation, model) do
    cond do
      update.kind not in context_kinds(model) ->
        Error.tuple(:unsupported, "Unsupported context kind for this Gemini model")

      update.provider_generation != generation ->
        Error.tuple(:invalid_argument, "Stale provider generation")

      not is_binary(update.id) or update.id == "" or not is_binary(update.content) ->
        Error.tuple(:invalid_argument, "Context requires a command ID and text")

      true ->
        validate_scope(update)
    end
  end

  def validate_update(_update, _generation, _model),
    do: Error.tuple(:invalid_argument, "Expected a ContextUpdate")

  defp validate_scope(%ContextUpdate{
         kind: :instruction,
         delegation_id: nil,
         task_id: nil,
         task_revision: nil,
         content: content
       }) do
    if nonempty_string?(content) and String.valid?(content),
      do: :ok,
      else: Error.tuple(:invalid_argument, "Instructions require nonempty UTF-8 text")
  end

  defp validate_scope(%ContextUpdate{kind: :instruction}),
    do: Error.tuple(:unsupported, "Gemini instruction updates apply to the entire session")

  defp validate_scope(_update), do: :ok

  # One message can contain audio, captions, lifecycle state and usage together.
  # Preserve each observation, with interruption before any new audio.
  def events(message) when is_map(message) do
    content = Map.get(message, "serverContent", %{})

    setup_events(message) ++
      flag(content, "interrupted", :interrupted) ++
      interim_transcripts(content) ++
      captions(content) ++
      parts(content) ++
      calls(message) ++
      flag(content, "generationComplete", :generation_complete) ++
      utterance_boundary(content) ++
      activity(content, message) ++
      voice_activity(message) ++
      optional(message, "usageMetadata", :usage) ++
      optional(message, "sessionResumptionUpdate", :resumption) ++
      optional(message, "goAway", :go_away) ++ optional(message, "error", :error)
  end

  def events(_message), do: [{:error, :invalid_message}]

  defp setup_events(message),
    do: if(Map.has_key?(message, "setupComplete"), do: [:ready], else: [])

  defp flag(content, key, event), do: if(content[key] == true, do: [event], else: [])

  defp utterance_boundary(content),
    do:
      if(content["turnComplete"] == true or content["interrupted"] == true,
        do: [:utterance_complete],
        else: []
      )

  defp optional(message, key, type) do
    case Map.fetch(message, key) do
      {:ok, value} -> [{type, value}]
      :error -> []
    end
  end

  defp activity(content, message) do
    case content["interactionStatus"] || message["interactionStatus"] do
      "IN_PROGRESS" -> [{:activity, :in_progress}]
      "IDLE" -> [{:activity, :idle}]
      _absent -> if(content["turnComplete"] == true, do: [{:activity, :idle}], else: [])
    end
  end

  defp captions(content) do
    for {key, speaker} <- [{"inputTranscription", :user}, {"outputTranscription", :assistant}],
        %{"text" => text} = part <- [content[key]],
        is_binary(text) and text != "" do
      {:transcript, Map.merge(%{speaker: speaker, delta: text}, transcript_metadata(part))}
    end
  end

  defp interim_transcripts(%{"interimInputTranscription" => %{"text" => text} = part})
       when is_binary(text) and text != "" do
    [{:interim_transcript, Map.merge(%{speaker: :user, delta: text}, transcript_metadata(part))}]
  end

  defp interim_transcripts(_), do: []

  defp transcript_metadata(part) do
    first = offset_ms(part["startOffset"])
    last = offset_ms(part["endOffset"])
    timed? = is_number(first) and is_number(last) and last >= first

    %{
      start_ms: if(timed?, do: first),
      end_ms: if(timed?, do: last),
      timing: if(timed?, do: :provider_audio_stream, else: :unavailable)
    }
    |> metadata(part, "languageCode", :language_code, &is_binary/1)
    |> metadata(part, "speakerLabel", :speaker_label, &is_binary/1)
    |> metadata(part, "finished", :finished, &is_boolean/1)
  end

  defp metadata(result, part, field, key, valid?) do
    value = part[field]
    if valid?.(value), do: Map.put(result, key, value), else: result
  end

  defp voice_activity(%{"voiceActivity" => %{"type" => type} = activity})
       when type in ["ACTIVITY_START", "ACTIVITY_END"] do
    [
      {:caller_speech,
       %{
         state: if(type == "ACTIVITY_START", do: :started, else: :finished),
         offset_ms: offset_ms(activity["audioOffset"])
       }}
    ]
  end

  defp voice_activity(_), do: []

  defp offset_ms(value) when is_binary(value) and byte_size(value) <= 32 do
    case Regex.run(~r/^(\d{1,8})(?:\.(\d{1,9}))?s$/, value) do
      [_, seconds] ->
        String.to_integer(seconds) * 1000

      [_, seconds, fraction] ->
        String.to_integer(seconds) * 1000 +
          String.to_integer(String.pad_trailing(fraction, 9, "0")) / 1_000_000

      _ ->
        nil
    end
  end

  defp offset_ms(_), do: nil

  defp parts(content) do
    for %{"inlineData" => data} <- get_in(content, ["modelTurn", "parts"]) || [],
        do: {:audio, data}
  end

  defp calls(message) do
    calls = for call <- get_in(message, ["toolCall", "functionCalls"]) || [], do: {:call, call}
    cancellations = get_in(message, ["toolCallCancellation", "ids"]) || []
    calls ++ Enum.map(cancellations, &{:cancel_call, &1})
  end

  defp setup(model, instructions, voice, history, native) do
    developers =
      for %{"role" => "developer", "content" => [%{"text" => text}]} <- history, do: text

    turns =
      for %{"role" => role, "content" => [%{"text" => text}]} <- history,
          role in ["user", "assistant"],
          do: %{role: if(role == "assistant", do: "model", else: "user"), parts: [%{text: text}]}

    config = %{
      model: "models/" <> model,
      generationConfig: %{
        responseModalities: ["AUDIO"],
        speechConfig: %{voiceConfig: %{prebuiltVoiceConfig: %{voiceName: voice}}}
      },
      systemInstruction: %{
        parts: Enum.map([instructions | developers] ++ [delegation_instruction()], &%{text: &1})
      },
      tools: [%{functionDeclarations: [declaration()]}],
      inputAudioTranscription: native.input,
      outputAudioTranscription: native.output,
      realtimeInputConfig: native.realtime,
      sessionResumption: %{},
      contextWindowCompression: %{slidingWindow: %{}},
      historyConfig: %{initialHistoryInClientContent: turns != []}
    }

    %{setup: config, history: turns, manual_activity?: native.manual_activity?}
  end

  defp declaration do
    %{
      name: @function,
      description: "Ask the application's backend to handle the caller's request or correction.",
      behavior: "NON_BLOCKING",
      parameters: %{
        type: "OBJECT",
        properties: %{
          request: %{type: "STRING", description: "The caller's request, without invented facts."}
        },
        required: ["request"]
      }
    }
  end

  defp delegation_instruction do
    """
    Use delegate_to_backend whenever the application instructions require backend work.
    The application owns validation, permissions, and execution. Calling the function is
    not proof work succeeded. Never invent backend facts. Continue listening while work
    runs. Application updates may arrive later, including after a clarification or an
    already-running response. Speak only the current verified result. Do not repeat an
    action just because a response is delayed.
    """
  end
end
