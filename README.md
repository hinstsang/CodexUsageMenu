# Codex Usage Menu

A small personal macOS menu bar app that reads Codex account rate limits from the local Codex app-server.

It does not send prompts to Codex or ChatGPT models. It only calls the local JSON-RPC method `account/rateLimits/read`.

## Build

```sh
./Scripts/build-app.sh
```

The app bundle is created at:

```text
.build/Codex Usage Menu.app
```

## Use

Open the app. It appears in the macOS menu bar as `Codex 99%`, where the number is the remaining percentage from the most constrained Codex usage window.

Click the menu bar item to see a compact dashboard with remaining usage, short-window usage, long-window usage, credits, and the last update time. You can refresh manually, open Codex, or quit from the same menu.
