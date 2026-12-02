defmodule OrderDesk.Provider do
  @moduledoc "Application-owned provider selection and credentials."

  def selected do
    case Application.get_env(:order_desk, :voice_provider, :openai) do
      :gemini ->
        options =
          [
            model: Application.get_env(:order_desk, :gemini_model),
            voice: Application.get_env(:order_desk, :gemini_voice)
          ]
          |> Enum.reject(fn {_key, value} -> is_nil(value) end)

        {Parlora.Providers.Gemini, [api_key: credential()] ++ options}

      :grok ->
        {Parlora.Providers.Grok,
         api_key: credential(),
         reasoning_effort: Application.get_env(:order_desk, :grok_reasoning_effort, :high)}

      :phonic ->
        options = [api_key: credential()]

        options =
          case Application.get_env(:order_desk, :phonic_model) do
            nil -> options
            model -> Keyword.put(options, :model, model)
          end

        {Parlora.Providers.Phonic, options}

      :openai ->
        {Parlora.Providers.OpenAI,
         api_key: credential(),
         diagnostic_sink: Application.get_env(:order_desk, :provider_diagnostic_sink),
         command_ack_timeout_ms:
           Application.get_env(:order_desk, :provider_command_ack_timeout_ms, 30_000)}
    end
  end

  def credential do
    key =
      case Application.get_env(:order_desk, :voice_provider, :openai) do
        :gemini -> :gemini_api_key
        :grok -> :grok_api_key
        :phonic -> :phonic_api_key
        :openai -> :openai_api_key
      end

    Application.get_env(:order_desk, key)
  end

  def session_options({module, _settings}, options)
      when module in [Parlora.Providers.Gemini, Parlora.Providers.Grok, Parlora.Providers.Phonic] do
    defaults = module.audio_limits(Keyword.get(options, :audio_format, %Parlora.AudioFormat{}))

    provider =
      case module do
        Parlora.Providers.Gemini -> :gemini
        Parlora.Providers.Grok -> :grok
        Parlora.Providers.Phonic -> :phonic
      end

    options
    |> Keyword.update(:limits, defaults, &Keyword.merge(defaults, &1))
    |> Keyword.update(
      :context,
      %{voice_provider: provider},
      &Map.put(&1, :voice_provider, provider)
    )
  end

  def session_options(_provider, options), do: options

  def greeting_kind(provider \\ Application.get_env(:order_desk, :voice_provider, :openai))
  def greeting_kind(:gemini), do: :speakable
  def greeting_kind(:phonic), do: :speakable
  def greeting_kind(_provider), do: :instruction

  def append_context(session, update) do
    case Parlora.append_context(session, update) do
      {:error, %{code: :unsupported}} when update.kind == :instruction ->
        Parlora.append_context(session, %{update | kind: :speakable})

      result ->
        result
    end
  end
end
