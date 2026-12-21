# Sumaki

Sumaki is a macOS desktop app for creating ASMR roleplay projects. It brings script writing, AI assisted generation, voice and sound effects, and video production into one workspace. This repository contains the Zig and DVUI version of the app.

## Requirements

- macOS
- Zig 0.15.1 or newer in the 0.15 series

The build uses a vendored copy of DVUI with a small patch for color emoji rendering. See [`vendor/dvui/SUMAKI.md`](vendor/dvui/SUMAKI.md) for details.

## Build and run

```sh
zig build
zig build run
```

Run the tests with:

```sh
zig build test
```

In the app's settings, choose an AI provider (Claude, OpenAI, Gemini, or a local Ollama instance) and enter any credentials needed for the features you use. ElevenLabs features require an ElevenLabs API key. The app stores its data under `~/Library/Application Support/Sumaki` on macOS. You can override that location with `SUMAKI_DATA_DIR`.

## License

Sumaki is released under the [MIT License](LICENSE). The vendored DVUI code and bundled fonts retain their own copyright notices and licenses in `vendor/dvui/LICENSE` and `assets/fonts/`.
