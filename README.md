# Legacy Office Translator

**Brings back "Translate the whole document" in Office 2016's Outlook**, after Microsoft switched off the service it used. Click it on a foreign-language email and your browser opens the email translated, layout intact.

It does this by standing in for Microsoft's retired translator on your own PC: a hosts-file entry sends Office to a small local service, which translates the email's text with a language model of your choice (via [OpenRouter](https://openrouter.ai), or a model on your own machine) and hands it back to Office.

> **It installs a certificate root.** It is constrained to one dead Microsoft address and its signing key is destroyed during install, and the installer proves both on your machine. Read [docs/SECURITY.md](docs/SECURITY.md) before installing. If that page does not convince you, don't install.

## Does it work for me?

| Product | Status |
|---|---|
| Outlook 2016 (standalone/MSI, 16.0), Windows 10 | **Works** |
| Word / Excel / PowerPoint 2016 "Translate Document" | Untested; likely the same mechanism |
| Office 2019 / 2021 (standalone) | Untested |
| Microsoft 365 | Not needed: it has its own, newer translator |

Tried it on something else? Please open an issue with what happened, so this table can be updated.

## What you need

- Windows 10 or 11, Office 2016 (standalone)
- [PowerShell 7](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows)
- An [OpenRouter](https://openrouter.ai) API key in `%USERPROFILE%\.config\openrouter\api_key.txt` (just the key), **or** a local model server (see [docs/MODELS.md](docs/MODELS.md))
- Nothing else listening on port 443 of your PC

## Install

1. Download or clone this repository somewhere permanent (the service runs from it).
2. Open **PowerShell 7 as administrator**, using the Windows account you use Outlook with.
3. ```powershell
   cd <where you put it>
   .\install.ps1
   ```
   Windows will ask you to confirm installing a certificate: click **Yes**. The installer shows each step and ends with a test translation.
4. **Restart Outlook.**

## Use

Open a foreign-language email and open Office's **Research** pane with **Translation** selected (the pane Office's own Translate command opens). Pick your languages, then **double-click** the green arrow under *Translate the whole document*.

- A **single** click only highlights the email; Office needs the double-click.
- Your browser opens at once with "Translating…" and turns into the translation a few seconds later.
- Clicking the same email again re-uses the translation (no extra cost).
- The "word or sentence" box at the top is not supported.

## Settings

`%LOCALAPPDATA%\LegacyOfficeTranslator\config.json`:

| Setting | Default | Meaning |
|---|---|---|
| `endpoint` | OpenRouter | any OpenAI-compatible chat completions URL |
| `model` | `anthropic/claude-haiku-5.5` | see [docs/MODELS.md](docs/MODELS.md) and `.\list-models.ps1` |
| `targetLanguage` | `English` | the language you want to read |
| `apiKeyFile` | `%USERPROFILE%\.config\openrouter\api_key.txt` | read at each call, never logged |
| `dailySpendCapUsd` | `0.50` | translations stop for the day after this much (OpenRouter only) |
| `keepJobsHours` | `24` | how long translated copies (they contain email text) are kept |
| `resultPort` | `8789` | local port for the result pages |

Changes apply to the next translation; no restart needed (except `resultPort`).

## Cost

About **$0.001–0.002 per email** with the default model. Every call is logged with its cost, taken from OpenRouter's own response, in `%LOCALAPPDATA%\LegacyOfficeTranslator\costs.csv`.

## When something is wrong

```powershell
.\doctor.ps1              # checks every piece and names the broken one
.\doctor.ps1 -Translate   # also runs a sample through the whole path (one tiny paid call)
```

Log: `%LOCALAPPDATA%\LegacyOfficeTranslator\service.log`.

## Uninstall

```powershell
.\uninstall.ps1            # PowerShell 7 as administrator; removes task, certificates, hosts entry, data
.\uninstall.ps1 -KeepData  # same, but keeps config, log and cost history
```

## Privacy

The **text** of emails you translate goes to the endpoint you configure (by default OpenRouter and the model provider behind it). Layout, images and attachments never leave your PC. For full privacy, use a local model. Nothing is sent to Microsoft.

## How it was figured out

[docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md) is the full story: the dead Microsoft address, the probes, the diagnostic log that cracked it, and why every odd-looking design choice is there.

## Not affiliated

Not affiliated with or endorsed by Microsoft. "Office", "Outlook" and "Microsoft Translator" are Microsoft trademarks, used here only to say what this works with.

## License

MIT, see [LICENSE](LICENSE).
