# Runs through the production provider. Writes only the fictional voice sample.
alias Parlora.{AdapterInit, AudioFormat, ContextUpdate, Event, ID, Limits}
alias Parlora.Providers.Gemini

defmodule Gemini4Probe do
  def run(voice, directory) do
    format = AudioFormat.pcmu()
    {:ok, limits} = Limits.new(Gemini.audio_limits(format), format)

    init = %AdapterInit{
      session_id: ID.new(),
      adapter_id: ID.new(),
      generation: 0,
      event_sink: self(),
      audio_format: format,
      limits: limits
    }

    {:ok, pid} =
      Gemini.start_link(init,
        api_key: System.fetch_env!("GEMINI_API_KEY"),
        model: "gemini-4-live",
        thinking_level: :minimal,
        voice: voice,
        instructions:
          "You are an order desk. When asked for the desk color answer blue. Always call delegate_to_backend for delivery dates. Report its answer."
      )

    try do
      receive do
        {:parlora_event, %Event{type: :ready}} -> :ok
        {:parlora_event, %Event{type: :failed}} -> raise "Live setup failed"
      after
        15_000 -> raise "Live setup timed out"
      end

      # Use the provider's actual 8 kHz output. Drain regularly at playout speed.
      reader = Task.async(fn -> drain(pid, []) end)

      try do
        speak(pid, "Read this line exactly once: Dr. Lee, order 124, Thursday at 2:45 PM.")
        {sample, _} = reply(pid, "lee")
        send(reader.pid, {:sample, self()})

        receive do
          {:sample, bytes} when byte_size(bytes) > 0 ->
            File.mkdir_p!(directory)
            File.write!(Path.join(directory, URI.encode_www_form(voice) <> ".ulaw"), bytes)
        after
          2000 -> raise "Missing voice audio"
        end

        speak(pid, "What is the desk color?")
        {before, _} = reply(pid, "blue")

        update(
          pid,
          :instruction,
          "The desk color has changed to amber. When asked for the desk color, answer amber."
        )

        speak(pid, "What is the desk color now?")
        {after_update, _} = reply(pid, "amber")
        speak(pid, "Please remind me of the desk color.")
        {later, _} = reply(pid, "amber")
        speak(pid, "Please look up the delivery date of order 124.")
        {order, calls} = reply(pid, "friday")
        true = calls == 1

        IO.puts(
          JSON.encode!(%{
            voice: voice,
            sample: sample,
            before: before,
            after_update: after_update,
            later_turn: later,
            delivery: order,
            tool_calls: calls
          })
        )
      after
        Task.shutdown(reader, :brutal_kill)
      end
    after
      Gemini.close(pid, ID.new(), :probe_complete)
      GenServer.stop(pid)
    end
  end

  defp drain(pid, acc) do
    {:ok, frames} = Gemini.read_audio(pid, 160)
    chunks = Enum.map(frames, & &1.data)
    accumulated = if acc, do: [acc, chunks]

    receive do
      {:sample, owner} ->
        # Generation can finish before paced playout. Collect the remaining
        # queued frames before taking the first utterance as an audition clip.
        tail = remaining(pid)
        send(owner, {:sample, IO.iodata_to_binary([accumulated, tail])})
        drain(pid, nil)
    after
      20 -> drain(pid, accumulated)
    end
  end

  defp remaining(pid) do
    case Gemini.read_audio(pid, 160) do
      {:ok, []} -> []
      {:ok, frames} -> [Enum.map(frames, & &1.data) | remaining(pid)]
    end
  end

  defp speak(pid, text), do: update(pid, :speakable, text)

  defp update(pid, kind, text, call \\ nil) do
    :ok =
      Gemini.append_context(pid, %ContextUpdate{
        id: ID.new(),
        kind: kind,
        content: text,
        delegation_id: call,
        provider_generation: 0
      })
  end

  defp reply(pid, expected) do
    collect(pid, expected, "", 0, System.monotonic_time(:millisecond) + 25_000)
  end

  defp collect(pid, expected, text, calls, deadline) do
    receive do
      {:parlora_event,
       %Event{type: :transcript_delta, payload: %{speaker: :assistant, delta: delta}}} ->
        collect(pid, expected, text <> delta, calls, deadline)

      {:parlora_event, %Event{type: :delegation_requested, payload: %{id: id}}} ->
        update(pid, :speakable, "Verified delivery for order 124 is Friday.", id)
        collect(pid, expected, text, calls + 1, deadline)

      {:parlora_event, %Event{type: :provider_activity, payload: %{state: :idle}}} ->
        if String.contains?(String.downcase(text), expected) do
          {text, calls}
        else
          collect(pid, expected, text, calls, deadline)
        end

      {:parlora_event, %Event{type: :output_interrupted, payload: %{token: token}}} ->
        :ok = Gemini.resume_output(pid, token)
        collect(pid, expected, text, calls, deadline)

      {:parlora_event, %Event{type: :failed}} ->
        raise "Live provider failed"
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        raise "Expected #{expected}, received #{inspect(text)} (calls #{calls})"
    end
  end
end

[voice, directory] = System.argv()
Gemini4Probe.run(voice, directory)
