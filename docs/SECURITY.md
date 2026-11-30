# Security: the certificate, and why it is safe

This tool installs a **root certificate** on your PC. That sentence should make you nervous, and this page is here to explain why, in this specific form, it is not a security hole. If anything below does not convince you, do not install it.

## Why a certificate is needed at all

Office 2016 talks to its translator over **HTTPS**, to the address `ssl.translatoruser.net`. Microsoft has switched that service off (the name now points at `0.0.0.0`). Pointing the name at your own PC with the hosts file is easy. The hard part is the "S" in HTTPS: Office will only talk to a server that can prove it *is* `ssl.translatoruser.net`, with a certificate your PC trusts. Nobody can get a real certificate for a Microsoft address, so the only way to satisfy Office is a certificate your PC trusts because *you* told it to.

We tested whether Office would accept an untrusted certificate. It does not: it hangs up mid-handshake, exactly like Windows' own HTTPS client does when it rejects a certificate. (Good: that is the correct behaviour.)

## Why a homemade root certificate is normally a bad idea

A root certificate is the top of the chain of trust. Windows ships with a few dozen, from companies whose whole business is keeping their signing keys safe. Windows believes **any** website certificate signed by any of them.

Add a homemade root and Windows will believe anything signed with *its* key, **for any website**. Whoever has that key can mint a certificate for your bank, your mail server or Windows Update, and your PC shows the padlock and believes it. A homemade root's key usually sits as a file on your disk, where any malware can copy it. From then on, anyone between you and the internet (a compromised router, a hotel network) can read and alter your encrypted traffic. Unrestricted roots are also trusted for signing *programs*, so a stolen key can make malware look legitimately signed.

When this project started, the author's AI assistant (Claude) refused to go down this road for exactly those reasons, and recommended using a browser's translate button instead. That was the right instinct and the wrong conclusion: the risk is real for an **unrestricted** root, and the textbook mitigations remove it. The author pushed back, and this is the result.

## What this installer does instead: three restrictions and a destroyed key

1. **Name constraint (critical).** The root is only allowed to vouch for one name: `ssl.translatoruser.net`. Windows refuses any certificate it signs for any other name. A stolen key could impersonate a dead Microsoft address and nothing else.
2. **Website use only.** The root and its one certificate carry "Server Authentication" and nothing else: no code signing, no email, no other purpose. Path length 0, so it cannot create sub-authorities either.
3. **The root's private key is destroyed** immediately after it signs the single certificate the service needs. After installation nothing exists, on your PC or anywhere, that can sign another certificate under this root. There is nothing left to steal that could be used against anything but that one dead name.

Plus: it is trusted **for your Windows user only** (`CurrentUser\Root`), not machine-wide.

## The installer proves it, on your machine, every time

Trusting documentation is not enough, so `install.ps1` tests the restrictions with Windows' own certificate validation *before* it destroys the key, and aborts (removing everything) if any test fails:

| Test | Must be | Why |
|---|---|---|
| The real certificate, used for a website | valid | it has to work |
| A decoy certificate for `decoy.example.com`, signed by the same root | **rejected** (`HasNotPermittedNameConstraint`) | proves the name constraint |
| The real certificate, used for code signing | **rejected** (`NotValidForUsage`) | proves the usage restriction |

Then it deletes the decoy and the root's private key, and confirms the key is gone. `doctor.ps1` re-checks the key is gone whenever you run it.

## What is left on your PC

- The root's **public** half in your user's Trusted Root store (useless for signing anything).
- One certificate for `ssl.translatoruser.net` with its private key, used by the service. If stolen, it impersonates `ssl.translatoruser.net` only, an address Microsoft has already turned off.
- A hosts line: `127.0.0.1 ssl.translatoruser.net`.

`uninstall.ps1` removes all three.

## Revocation

Homemade certificates have nowhere to check whether they were revoked. Office treats "could not check" as acceptable (Windows' `curl.exe` does not, unless told `--ssl-revoke-best-effort`). This tool does **not** switch off revocation checking anywhere on your system.

## The other privacy question: where your email text goes

The **text** of an email you translate (not its layout, images or attachments) is sent to the translation endpoint you configure. By default that is OpenRouter, which passes it to the model you choose. That is not Microsoft, but it is not private either. If that matters, point `endpoint` at a model running on your own machine (see the README). Translated copies are kept on your disk for `keepJobsHours` (default 24) and then deleted.
