# A model key

Harness does not come with a model. It calls one you choose, with a key
of your own, and you pay the provider for what you use. This page says
where a key comes from.

## The short version

1. Pick a provider below and make an API account there.
2. Add a payment method or credit, and make a key.
3. Give it to harness: the desk app asks for it on its first start; on
   the command line, `harness secret add anthropic` (or `openai`,
   `openrouter`) asks for it without showing it.

On macOS the key goes to the Keychain and on Windows to the Credential
Manager, not to a file harness writes. On Linux it goes to a file in
`secrets/` that only your user can read; that file is not encrypted.
The key never goes to the chat. Don't paste a key into a conversation with any
agent.

## A chat subscription is not an API key

Claude (claude.ai) and ChatGPT subscriptions are for those apps. The API
is a separate account with its own billing, paid by use, and a key from
it is what harness needs. Signing in to harness with a chat account is
not possible.

Some Claude plans include monthly API credits you can claim for an API
account: Anthropic's page
<https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers>
has the current rules.

## Where to make one

| Provider | Where the key is made | In harness |
|---|---|---|
| Anthropic (Claude) | <https://platform.claude.com/settings/keys>, in the Claude Console | `harness secret add anthropic`, or `ANTHROPIC_API_KEY` |
| OpenAI | <https://platform.openai.com/api-keys> | `harness secret add openai`, or `OPENAI_API_KEY` |
| OpenRouter (many models, one key) | <https://openrouter.ai/settings/keys> | `harness secret add openrouter` |
| Venice | <https://venice.ai/settings/api> (an "Inference Only" key is enough) | `harness secret add venice`, or `VENICE_API_KEY` |
| Ollama, on this computer | No key. Install Ollama, `ollama pull llama3.1:8b`, keep it running | `harness init --provider local` |

`harness init` asks which one; Enter takes the one whose key variable
is set (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `VENICE_API_KEY`), else Anthropic. A gateway of
your own (omnigate, or anything that speaks the Anthropic Messages or
OpenAI Chat Completions format) works too: [Models](models.md).

## What it costs

You pay the provider per call, by the amount of text read and written.
Harness shows no bill and takes no share. Set a spending limit in the
provider's console before you leave harness running with schedules: a
schedule calls the model each time it fires.

`harness init` picks a small model for Anthropic (`claude-haiku-5-5`,
with `claude-haiku-4-5` for helpers and memory), which keeps everyday
use cheap. `harness config set model.model NAME` changes it. A model on
your own computer costs nothing per call, and small ones follow tool
instructions less reliably.

## Checking it

```
harness doctor
```

says whether a key is stored, whether the provider answers and whether
it has the model you named. A refused call names the reason in the chat:
no key, a wrong key, no credit, or a model the provider does not have.

## Taking a key away

`harness secret rm anthropic` removes it from the key store. Revoke the
key in the provider's console as well if it may have been seen: removing
it from harness does not make it invalid.
