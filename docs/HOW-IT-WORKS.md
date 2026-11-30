# How it works, and how we found out

This was a rig job, worked out by probing rather than from documentation, because Microsoft never documented the part that matters. This page records what was found and how, so you can check it, fix it if it breaks, or adapt it.

## The breakage

Office 2016 (the standalone/MSI version, not Microsoft 365) has two translate buttons in the Research pane:

- **Translate a word or sentence** (the box at the top), and
- **Translate the whole document** (lower), which used to open the translation in your web browser.

Both stopped working. Clicking did nothing at all.

## Finding 1: Microsoft switched the service off, on purpose

Office's translator is registered in the registry as a "research service provider":

```
HKCU\Software\Microsoft\Office\16.0\Common\Research\Sources\{62E1D68D-E1C4-4CC5-9D0C-D4B7999C4BE6}
  ProviderName     = Microsoft® Translator
  QueryPath        = https://ssl.translatoruser.net/officetrans/httpquery.aspx
  RegistrationPath = https://ssl.translatoruser.net/officetrans/register.asmx
```

Resolving `ssl.translatoruser.net` through DNS-over-HTTPS (so no local router or filter could interfere) shows Microsoft's own DNS points it to **`0.0.0.0`**, a deliberate dead end. A second service it used, `rr.office.microsoft.com`, no longer exists at all. Nothing on your machine is blocking it.

## Finding 2: the two buttons behave differently

We repointed `QueryPath` at a logger on `http://127.0.0.1:8787` and clicked:

- **Word or sentence**: Office sent a standard, documented *Research Services* SOAP `Query` (the 2003-era Office Research SDK format) containing the text and the language pair. So that button honours the registry and could be served by anything speaking that protocol.
- **Whole document**: nothing reached the logger. A connection capture showed Outlook instead opening **HTTPS to port 443**.

## Finding 3: Office checks the certificate properly

A throwaway listener on `127.0.0.1:443` with an untrusted certificate: Outlook hung up mid-handshake every time. Calibrated against Windows' own `curl.exe` (same TLS library, Schannel): when curl *checked* the certificate it failed in exactly the same way (curl error 60); told to ignore certificate errors it connected fine on TLS 1.2. Conclusion: not a protocol mismatch; Office rejects untrusted certificates. That is what led to the certificate in [SECURITY.md](SECURITY.md).

## Finding 4: what name does it check? (the diagnostic log)

With a trusted, constrained certificate in place, Outlook still hung up. Guessing stopped working, so we used Windows' **CAPI2 diagnostic log** (`Microsoft-Windows-CAPI2/Operational`; off by default, needs admin to enable and read). It records every certificate check an application makes, including the server name it compared against and the exact reason for failure. It showed:

```
Verify Chain Policy  OUTLOOK.EXE  serverName="127.0.0.1"  subject="ssl.translatoruser.net"
  -> 800B010F The certificate's CN name does not match the passed value.
```

Outlook was checking against `127.0.0.1` because we had earlier changed `QueryPath` to `http://127.0.0.1:8787` and Outlook had cached it. So:

> **The whole-document button takes its *host* from `QueryPath`, forces HTTPS and port 443, and POSTs to `/officetrans/httpquery.aspx`.**

With `QueryPath` back to normal and Outlook restarted, it asks for `ssl.translatoruser.net`. Two more facts:

- A name resolving to `0.0.0.0` is refused by Windows outright (it does not land on your PC), hence the hosts entry `127.0.0.1 ssl.translatoruser.net`.
- If you ever change `QueryPath`, restart Office: it caches research provider settings.

## Finding 5: the request, and what Office does with the reply

```
POST /officetrans/httpquery.aspx?lcidFrom=1033&lcidTo=1028&lcidUI=1033 HTTP/1.1
Content-Type: application/x-www-form-urlencoded
Host: ssl.translatoruser.net

<html> ...the whole email, as Word-generated HTML, styling included... </html>
```

The body is raw HTML (despite the content type). The language codes did not match the settings in the pane, so they are ignored; the target language comes from `config.json`.

Office **saves the response body** to `%LOCALAPPDATA%\Microsoft\Windows\INetCache\Content.MSO\<random>.html` and opens that file in your browser. An empty reply gives a blank page, which is how we confirmed it.

## Finding 6: speed, and the freeze

- Sending the whole HTML (30+ KB of styling) to a model and asking for it back took ~60 seconds. **Outlook gave up and dropped the connection** before the answer arrived. So the service only sends the *visible text* pieces, as a numbered list, and puts the translations back into the untouched original markup. That brought it to 4 to 13 seconds.
- Outlook **freezes** while it waits ("Not responding" if you keep clicking). So the service now answers *instantly* with a small "Translating…" page that redirects your browser to `http://127.0.0.1:8789/r/<id>`, does the translation in the background, and that page swaps itself for the translation when ready.
- Word "text boxes" arrive as `<img alt="Text Box: …">`; when the image is missing the browser shows the alt text, so `alt` and `title` attributes are translated too, as is the page `<title>`.
- With a plain list, a model once merged two neighbouring fragments (24 answers for 25 questions). Numbered keys fixed it; a fragment the model drops simply stays untranslated.
- A **single** click on the button only highlights the email; the request never leaves Outlook. **Double-click.**

## Cost tracking

Every call to OpenRouter is logged in `%LOCALAPPDATA%\LegacyOfficeTranslator\costs.csv`, with the cost taken from OpenRouter's own response (`usage.cost`) and the generation id. A `PENDING` row is written *before* each call: during development a call that was killed mid-flight was billed but never reported its cost, and only showed up when the log was reconciled against OpenRouter's meter. A `PENDING` row without a matching cost row means: check your OpenRouter activity page.

## Files

| File | Role |
|---|---|
| `src/service.ps1` | listens on 127.0.0.1:443 (Office) and 127.0.0.1:8789 (result pages) |
| `src/translate-job.ps1` | one background translation |
| `src/translator-core.ps1` | splits HTML into translatable pieces, calls the model, reassembles |
| `install.ps1` / `uninstall.ps1` | everything in, everything out |
| `doctor.ps1` | checks each piece; `-Translate` runs a sample through the full path |
| `list-models.ps1` | live model list with prices; `-Try <model>` test-translates the sample |
