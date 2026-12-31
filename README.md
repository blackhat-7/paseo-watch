English | [简体中文 · original single-host guide](README.zh-CN.md)

# Paseo Watch

Check your Paseo agents, start work, reply to a chat and review permission requests from Apple Watch. Run a private gateway on each computer you want to reach. The Watch keeps the two connections separate.

**[Set up the Watch and gateways](docs/setup.md)** · **[Use voice and Siri](docs/voice.md)** · **[Diagnose a voice request](docs/voice.md#diagnostics)**

## Using Paseo

- **Start work.** Open Paseo from the watch face and speak after the haptic. For a manual task, choose a computer, workspace, provider/model and effort. Type or dictate the prompt.
- **Find a chat.** Tap an active chat on the home screen or open **PC** or **Mac** for the full list. Swipe left to archive an agent.
- **Follow progress.** Commands, edits and thinking indicators appear inline. Tap a tool for details. Edit previews include up to 4,000 characters of diff. Raw output and private reasoning stay off the Watch.
- **Read at your pace.** Scroll up to pause following. Tap the down arrow to return to the latest message. Reply and Stop scroll with the chat.
- **Open a link.** Tap the link or its site button. Paseo asks watchOS for a private web session. Some sites may show a sign-in prompt or fail to load. Paseo ignores the callback and sends no gateway credentials to websites.
- **Review permissions.** Open the request from the list or chat and tap **Allow** or **Deny**. Voice commands cannot approve permissions.

While the screen is dim, only the open chat can keep checking for its reply. Checks stop when the turn ends or the app enters the background. The Watch refreshes on wake.

## Sample screens

Rendered previews with sample data.

| Agent list | Agent chat |
| --- | --- |
| <img src="docs/screenshots/agents.png" width="208" alt="Agent list"> | <img src="docs/screenshots/chat.png" width="208" alt="Agent chat"> |

## Development

| Area | Source |
| --- | --- |
| Watch UI, microphone and Siri shortcuts | [Apps/PaseoWatch](Apps/PaseoWatch) |
| Watch face and Smart Stack | [Apps/PaseoWatchWidget](Apps/PaseoWatchWidget) |
| Chat state, routing, Markdown and HTTPS | [PaseoWatchCore](Packages/PaseoWatchCore) |
| Local Node.js gateway and speech worker | [Gateway](Gateway) |

Run the checks from the repository root. See [AGENTS.md](AGENTS.md) for Watch build checks and rules for keeping local settings private.

```sh
node --test Gateway/server.test.mjs
swift test --package-path Packages/PaseoWatchCore
```

## License

Paseo Watch is an unofficial community client maintained separately from Paseo. The original code in this repository is released under the [MIT License](LICENSE). Third-party assets retain their own terms.
