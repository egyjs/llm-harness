# LLM Harness

A **very lightweight** local LLM harness for Windows: start a model from a Hugging Face link, get a chat UI in Chrome, and stop it by closing the window.

No Electron, no Python, no Docker, no extra frontend to install. The whole tool is **one PowerShell script** plus the chat web UI that ships inside [llama.cpp](https://github.com/ggml-org/llama.cpp)'s `llama-server`.

```
Start Menu shortcut  ->  hardware compatibility check  ->  llama-server -hf <huggingface link>  ->  Chrome opens the chat UI
```

## Features

- **Hugging Face link -> running model**: paste any GGUF repo link into `model.txt` (or pass it with `-Model`). llama.cpp downloads it from Hugging Face and serves it locally.
- **Hardware compatibility check** before every launch: compares the model size with your GPU VRAM (NVIDIA via `nvidia-smi`), free system RAM and free disk space, then prints a verdict (`EXCELLENT` / `GOOD` / `FAIR` / `POOR` / `NOT COMPATIBLE`) and asks before starting a risky setup.
- **Built-in lightweight chat harness** served at `http://127.0.0.1:8080` and opened in Chrome.
- **OpenAI-compatible API** at `http://127.0.0.1:8080/v1` so other tools/agents can use the same local model.
- **One-click launch** from a Start Menu shortcut, plus single-instance behaviour: clicking again while the server is running just opens Chrome; clicking while it is still downloading/loading shows an info message instead of starting a duplicate. A named mutex guards against double launches.
- **Progress in the launcher window**: while the first-run download/load is in progress it prints `...downloading/loading model: 310 / 2,594 MB (11%) ...` every 10 s until the server is ready.
- **No terminal needed**: logs stream in the server window; close it to stop the model.

## Requirements

- Windows 10/11
- PowerShell 5.1+ (built in)
- Google Chrome (falls back to the default browser if missing)
- `llama` CLI from llama.cpp:

  ```powershell
  irm https://llama.app/install.ps1 | iex
  ```

- Optional: an NVIDIA GPU with a recent driver for GPU acceleration (CPU-only works too, just slower).

## Install

```powershell
git clone https://github.com/egyjs/llm-harness.git
cd llm-harness
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

`install.ps1` creates the **LLM Harness** Start Menu shortcut, creates `model.txt` from `model.example.txt` if needed, and reports whether `llama` was found. Add `-DesktopShortcut` to also create a desktop shortcut.

Then edit `model.txt` and paste the Hugging Face model you want, and launch **LLM Harness** from the Start Menu.

## Choosing a model (`model.txt`)

Only the first non-comment line is used. Accepted formats:

| Format | Example |
| --- | --- |
| HF repo page | `https://huggingface.co/unsloth/Qwen3.5-9B-GGUF` (picks `Q4_K_M` by default) |
| HF file page | `https://huggingface.co/<user>/<repo>/blob/main/<file>.gguf` |
| Short form | `unsloth/Qwen3.5-9B-GGUF:Q4_K_M` |
| Local file | `C:\models\my-model.gguf` |

When you give a whole repo or short form, the launcher asks the Hugging Face API which GGUF file llama.cpp will pick (respecting the quant, ignoring `mmproj` vision files, handling split `-00001-of-0000N.gguf` shards, preferring plain over `MTP` variants) and passes that exact file to llama.cpp with `--hf-file`.

Gated/private repos work if you set a `HF_TOKEN` environment variable or pass extra args in `args.txt`.

## Hardware compatibility check

Before launching, the script prints a report like:

```
Hardware check
----------------------------------------------------------------
  CPU   : AMD Ryzen 7 7735HS with Radeon Graphics (8 cores / 16 threads)
  GPU   : NVIDIA GeForce RTX 4060 Laptop GPU (8.0 GB VRAM, 6.0 GB free)
  RAM   : 39.2 GB total, 20.6 GB free
  Disk  : 120.5 GB free on C: (model cache: C:\Users\me\.cache\huggingface\hub)
  Model : Qwen3.5-9B-Q4_K_M.gguf (~5.29 GB, already cached)
----------------------------------------------------------------
  Result: GOOD - Fits in VRAM, but free VRAM is tight - close other GPU apps; a few layers may use CPU/RAM.
```

How the verdict is computed (model size is the real GGUF size in GiB):

| Verdict | Meaning |
| --- | --- |
| `EXCELLENT` | Model + ~0.7 GB runtime overhead fits in **free** GPU VRAM. Full GPU offload. |
| `GOOD` | Fits in total GPU VRAM but free VRAM is tight; some layers may fall back to CPU/RAM. |
| `FAIR` | Splits between GPU and RAM (CPU offload). Works, slower. |
| `POOR` | Heavy CPU offload / most RAM needed, or low disk for download. |
| `NOT COMPATIBLE` | Larger than VRAM + RAM, or no NVIDIA GPU and too large for RAM. |

Disk check: models are downloaded into the Hugging Face hub cache (`%USERPROFILE%\.cache\huggingface\hub`, or `HF_HOME` / `HF_HUB_CACHE` if set). If the GGUF file is not already there, free disk on that drive must be at least `model size + 2 GB`.

`POOR` and `NOT ...` verdicts open a **Start anyway?** dialog with your hardware summary. `EXCELLENT`, `GOOD` and `FAIR` start automatically.

## Files

| File | Purpose |
| --- | --- |
| `start-llm-harness.ps1` | The whole tool: config parsing, HF lookup, hardware check, server launch, Chrome open, log streaming. |
| `install.ps1` | Creates the Start Menu (and optional desktop) shortcut. |
| `model.txt` | Your model link (created on install, ignored by git). |
| `model.example.txt` | Template with accepted link formats. |
| `args.txt` | Optional extra `llama serve` arguments (e.g. `-c 16384`). |
| `logs/` | Server stdout/stderr logs from the last run. |

## Usage from a terminal

```powershell
# use the link in model.txt
.\start-llm-harness.ps1

# override the model for this run
.\start-llm-harness.ps1 -Model "unsloth/Qwen3.5-9B-GGUF:Q4_K_M"

# custom port, don't open Chrome
.\start-llm-harness.ps1 -Port 8081 -NoBrowser
```

Clicking the shortcut while the server is already running just opens Chrome. If a launcher is already downloading/loading the model, a second launch shows an info message instead of starting a second copy; once the server is up, Chrome opens automatically in the original launch. While the model is loading, the tab/window from a previous session may say "Server unavailable - Retry" until llama-server starts listening on port 8080; use the new Chrome window that opens when it is ready (or press Retry then).

## Talking to the model from other harnesses / agents

While the window is open, the server exposes an OpenAI-compatible endpoint:

```
Base URL: http://127.0.0.1:8080/v1
API key : (any non-empty string, e.g. local)
Model   : see http://127.0.0.1:8080/v1/models
```

### OpenCode auto-discovery

OpenCode V2 can read the model list straight from the running server, so whatever model the harness is currently serving shows up automatically in `opencode models` and `/models`. Add this provider to `~/.config/opencode/opencode.jsonc`:

```jsonc
{
  "$schema": "https://opencode.ai/config.json",
  "providers": {
    "hermes": {
      "name": "Hermes (LLM Harness)",
      "package": "@opencode/ai/providers/openai-compatible",
      "settings": {
        "baseURL": "http://127.0.0.1:8080/v1",
        "apiKey": "local"
      },
      "discovery": { "format": "openai" }
    }
  }
}
```

Then list / use it:

```sh
opencode models                                  # includes hermes/<model-id>
opencode run --model "hermes/<model-id>" "hi"
```

`discovery.format: "openai"` makes OpenCode poll `http://127.0.0.1:8080/v1/models` (on startup, on config change, and every 10 minutes), so switching the model in `model.txt` and relaunching the harness changes the `hermes/...` entry without editing OpenCode's config. The provider is simply unavailable while the harness window is closed.

## Stopping

Close the server window (or press `Ctrl+C` in it). That terminates the model server.

## License

MIT
