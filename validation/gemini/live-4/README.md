# Gemini 4 Live qualification

The December 2, 2026 run used the Gemini development Keychain entry, the
production Elixir adapter, and fictional OrderDesk and BookingDesk data. Gemini
4 Live was opt-in during this qualification and now defaults to the tested fast mode when Gemini is selected. The comparison supports the fast mode for ordinary calls.

| Check | Observation |
| --- | --- |
| Mid-call instructions | Puck, Arlo and Authoritative Advisor 1 each gave the initial desk color, used the new color on the next two turns, and then returned Friday from one backend lookup. An additional Puck run passed with explicit `MINIMAL`. |
| OrderDesk browser | Five of six scenarios passed on the initial live run, including caller interruption and reconnect. The draft-correction call failed before readiness. It passed on an isolated retry. All six deterministic scenarios passed. |
| OrderDesk phone | All three voices returned the seeded order status over the development Twilio number. One Arlo session closed before readiness and passed on retry. The harness verifies the completed job, the spoken-result caption and nonzero remote audio. Temporary number routing was restored after each call. |
| Clean booking | All 14 checks passed, including Thursday's corrected slot, one confirmed booking and one simulated reminder. |
| Café booking | Both models reached the 210-second deadline. Gemini 4 greeted the caller and submitted no lookup. Gemini 3.8 reached insurance verification. Both sessions reported zero adapter failures. |
| Background thinking | Two spoken `MINIMAL` trials produced the corrected Thursday 2:45 PM appointment and the verified reference Maple. Two `HIGH` trials reached the 55-second deadline. One dispatched both lookups but spoke progress updates without the confirmed time. The other never dispatched the first lookup. |

The clinic runs used the same `clips/reminders` synthetic caller and the bundled
café manifest for both noise runs. These observations are from bounded fixtures.
No end-to-end latency improvement or human voice preference was established.

## Reproduce the instruction and voice check

From the repository root on the development Mac, run one session per voice.
The probe writes only the first fictional readback to the selected directory.
It captures mono G.711 μ-law at 8 kHz from the provider adapter.

```sh
for voice in Puck en-us-arlo en-us-advisor-1; do
  PARLORA_PROVIDER=gemini python3 scripts/with_keychain.py \
    mix run validation/gemini/live-4/adapter_probe.exs "$voice" tmp/gemini-voice-samples
done
```

The readback contains four details, Dr. Lee, order 124, Thursday and 2:45 PM.
A local Whisper base.en transcription recovered all four from each of the three
adapter recordings. A separate audition used the same four details as the opening
in an isolated copy of OrderDesk. On three development-number calls, the synthetic
Twilio SDK caller captured the remote greeting before sending any caller speech.
Whisper base.en recovered all four details from each received greeting as well.
The voices varied the wording. The sample size does not rank their intelligibility.
[Recorded outcomes](summary.json) include the independent phone transcripts.

## Reproduce the reasoning comparison

The direct Live API pilot streams synthetic caller speech and silence at 16 kHz.
A Wednesday lookup triggers the spoken Thursday correction. The simulated backend
closes the obsolete lookup and supplies the current answer. A pass requires both
requested days in order, generated audio, the verified time and reference, and
the end of the model interaction. It never submits a real booking. The second
pair of trials also bounded the obsolete lookup independently at eight seconds.

```sh
for level in minimal high; do
  PARLORA_PROVIDER=gemini python3 scripts/with_keychain.py \
    uv run --no-project --with 'websockets>=15,<16' \
    validation/gemini/live-4/booking_pilot.py "$level"
done
```

Google documents separate completion and function-response scheduling rules for
the two modes. [Live API tools](https://ai.google.dev/gemini-api/docs/live-api/tools)
and [thinking modes](https://ai.google.dev/gemini-api/docs/live-api/thinking).
