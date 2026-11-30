# Choosing a model

The service works with any **OpenAI-compatible chat endpoint**. Set `endpoint` and `model` in
`%LOCALAPPDATA%\LegacyOfficeTranslator\config.json` (created by `install.ps1`).

What the job needs from a model: decent quality in your source language, speed (Office users are waiting), and **strict instruction-following** (it must hand back a JSON object with exactly the keys it was given). Big "reasoning" models are slower and more expensive for no gain here.

## Tested

| Model (OpenRouter id) | Result | Speed | Cost per email |
|---|---|---|---|
| `anthropic/claude-haiku-5.5` (**default**) | natural Dutch→English; names, prices, dates and links kept intact; followed the numbered-keys format every time once it was introduced | 4–13 s | ~$0.0007 (short letter) to ~$0.002 (large newsletter) |

Prices as listed by OpenRouter in November 2026: $0.10 per million input tokens, $0.50 per million output tokens.

## Untested candidates

These were on OpenRouter's list at the time of writing and should be suitable. **They have not been tested with this tool.** Try one before switching:

```powershell
.\list-models.ps1                 # live shortlist with current prices
.\list-models.ps1 -Try mistralai/mistral-small-3.2-24b-instruct   # translate the sample, show time, cost, result
```

| Model | Why you might pick it | Price (Nov 2026, in / out per million tokens) |
|---|---|---|
| `mistralai/mistral-small-3.2-24b-instruct` | cheapest decent option; European company | $0.07 / $0.20 |
| `openai/gpt-5-mini` | strong general quality | $0.25 / $2.00 |
| `google/gemini-2.5-flash` | fast, large context | $0.30 / $2.50 |
| `anthropic/claude-haiku-4.5` | previous Haiku | $1.00 / $5.00 |

Prices change; `list-models.ps1` asks OpenRouter live rather than trusting this table.

## Fully local (nothing leaves your PC)

Any local server with an OpenAI-compatible API works. For example with [Ollama](https://ollama.com):

```json
"endpoint": "http://localhost:11434/v1/chat/completions",
"model": "qwen2.5:7b"
```

No API key is needed for a local endpoint, the daily spending cap does not apply, and no costs are recorded (there are none). Quality and speed depend on your hardware and the model; a mid-range graphics card running a 7–8B model handles everyday email. Untested with this tool so far: try it with `doctor.ps1 -Translate`.
