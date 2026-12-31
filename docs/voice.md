# Voice and Siri

[Overview](../README.md) · [Set up the gateways](setup.md) · [Gateway settings](#gateway-settings) · [Diagnostics](#diagnostics)

## Speak from the Watch

Open Paseo from the watch face and allow microphone access the first time. Wait for the haptic and say the whole request. For example, “Start a chat in Downloads on my Mac and list the newest files.” Paseo uses the folder and computer to choose where to work. The agent receives “list the newest files.”

- **Finish.** The ring fills during a pause and resets as you continue. After 3.5 seconds of quiet the Watch finishes automatically. Tap the checkmark to finish sooner or **×** to cancel. Reduce Motion keeps the orb still.
- **Start again.** After four seconds without speech the microphone switches off. Scrolling the list or opening a chat cancels listening. Tap **Ask anything** to speak again or use the keyboard to type or dictate.
- **Review.** A complete quick task gets a brief preview. Tap **Send now** to skip the countdown or **×** to cancel. If Paseo needs input, a haptic and **Review** appear. Edit the text or tap **Add detail** for missing work, then tap **Send**.
- **Follow up.** The chat opens when the computer confirms delivery. Keep your wrist up to hear the answer. **Reply** sends to that specific chat after a cancellable preview. Permissions always require separate review.

If the screen dims after you start speaking, Paseo can finish the sentence. Lowering your wrist before speaking or leaving the app stops the microphone. Sending waits for a visible preview or confirmation. The full countdown starts again on wake.

If you leave while a recording is being processed and the Watch receives a result, tap **Resume request** to continue. One unsent request stays in memory for five minutes. Tap **×** to discard it. A new request replaces it. **Try again** reuses the transcript if interpretation failed.

## Where a task runs

| Request | Destination |
| --- | --- |
| Quick task without a computer | PC Downloads, or Mac Downloads if the PC is offline |
| Named computer | Only that computer |
| Default quick task on PC | Active OMP LCT model at High effort, otherwise Codex GPT-6.2 Sol at Medium |
| Default quick task on Mac | Codex GPT-6.2 Sol at Medium |
| Explicit local model or LCT | Only a matching available local model |

The Watch resolves the computer, folder and model against live gateway data. A named destination stays selected even if unavailable. If a submission fails, check the chat before trying again. Paseo never automatically resends it to another computer.

Each spoken creation uses one request ID for `agent.create.request`. The gateway rejects leftover launch instructions at the start of the work. It asks the agent to work in the selected chat and leave approvals to the user. The agent retains its usual tools.

## Siri on Apple Watch

Say **“Siri, talk to Paseo”**, wait for the question, then describe the task, folder, computer, model and effort in any order. You can change earlier choices in a later answer. Say “Yes” to confirm, “No” to cancel or “Actually, use the local model with high effort” to revise. Review the updated proposal before confirming. In the app, tap **Change** to edit the draft.

Siri also recognizes direct shortcuts, including “Use Paseo and tell me which agents are running.” If Siri opens the app instead, the home screen shows the same activity. Shortcuts are also available in the Shortcuts app.

| Say | What happens |
| --- | --- |
| “Paseo status” or “What's running in Paseo?” | Hear a brief overview and see active chats on the PC and Mac. |
| “What needs my attention in Paseo?” | Check for pending input and failed agents. |
| “Check a chat in Paseo” | Say a task, project or branch when asked. Include “on Mac” or “on PC” to narrow the matches. |
| “Read the latest reply in Paseo” | Hear a short excerpt from the selected chat. Siri skips fenced code blocks. |
| “Reply in Paseo” | Dictate a follow-up and confirm the destination and message. |
| “Start a new task in Paseo” | Describe the task and any preferences together. Review or change the proposal before it starts. |

Opening a chat or using **Check a Chat** selects its computer, server and chat ID. Status checks leave the selection alone. If the computer is offline or the chat is gone, choose a different chat explicitly.

## Gateway settings

Set these on each private gateway that handles speech. Keep `server.mjs`, `unix-websocket.mjs`, `transcribe.mjs`, `speech-worker.mjs` and `voice.mjs` together. Restart the gateway after changing its configuration.

| Variable | Value |
| --- | --- |
| `PASEO_VOICE_FFMPEG` | Absolute path to FFmpeg for decoding the Watch’s 16 kHz mono AAC audio |
| `PASEO_VOICE_SHERPA` | Absolute path to `sherpa-onnx-offline` for local English transcription |
| `PASEO_VOICE_SHERPA_ADDON` | Optional native `sherpa-onnx.node` module for faster transcription |
| `PASEO_VOICE_CODEX` | Absolute path to the Codex CLI, signed in with ChatGPT, to enable interpretation |
| `PASEO_VOICE_LCT_MODELS_URL` | Trusted model list used by OMP, such as `http://127.0.0.1:6868/v1/models` |
| `PASEO_VOICE_LOCAL_MODELS` | Optional comma-separated `provider/model` IDs for other providers. Static entries cannot verify availability. |

**Transcription.** The gateway uses Paseo’s Parakeet model in `~/.paseo/models/local-speech/sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8`. When speech starts, an empty preparation request lets the native worker load the model. It uses a fresh stream per recording and exits after five idle minutes. The command-line recognizer handles worker failures. Temporary recordings are removed after use.

**Interpretation.** New requests can combine transcription and interpretation in one read-only call. Replies in an open chat and extra details use transcription alone. Common status and simple setup requests can skip interpretation. The gateway checks a loopback LCT endpoint for a single free model. It allows 80 ms for availability and 900 ms total for local interpretation. A missing, busy, slow or uncertain model can trigger a request to GPT-6 Luna at Low effort. Without a loopback endpoint, the gateway uses Codex directly.

**Privacy.** Codex interpretation uses account quota. The interpreter receives the current utterance with a fixed request category, instructions and response format. It receives no files, chat history, model catalog or workspace list. Asking for local execution still allows Codex to interpret the request. A task executed by Sol runs through Codex.

**Model availability.** For LCT the gateway checks the live model list against Paseo’s OMP catalog and verifies availability again before creation. The gateway never starts a model server. If a model changes during review, start a fresh request.

## Diagnostics

Match the random `trace` ID across these files. Event timestamps are UTC.

| Location | File | Retention |
| --- | --- | --- |
| Watch app container, accessible via the paired Mac | `Library/Caches/voice-events.jsonl` | Up to 32 KiB |
| Each gateway | `~/.config/paseo-watch/voice-events.json` | Most recent 160 events |

Check the last stage, elapsed time and error code on each device. A Watch attempt may stop before the gateway sees it. A successful upload alone does not mean a task was submitted. Look for `create` or `message` on the Watch and the matching `create` or `send` result on the gateway.

Diagnostics run asynchronously without extra network requests. They exclude audio, transcripts, prompts, replies, file paths, credentials, routine polling and individual microphone samples.
