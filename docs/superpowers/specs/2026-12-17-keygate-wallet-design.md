# keygate wallets: a key an agent can use and never hold

Written on 2026-12-17 by the Mac session. The owner asked for "a dedicated
agent wallet ... inside the key thing we have now" and then "build them" to
the four choices below. Every **Call** is the Mac session's, for the owner
to overrule.

## Intent

Until now yieldmcp signed with a key harness gave it in an environment
variable: the program that reads Kamino's API and a public RPC also held
the key. After this change the key lives only in keygate. keygate makes
it, keeps it in the system's store (the macOS Keychain, the Windows
Credential Manager, a file only you can read on Linux), and signs a
transaction only after checking it against the wallet's rules itself. yieldmcp asks keygate for each
signature and never sees the key.

## Calls

**Call 1: keygate makes the key.** `keygate wallet new NAME` makes a key
from the system's secure random numbers, stores it, and prints only the
address. There is no import: a wallet keygate holds is one whose key has
never been anywhere else.

**Call 2: keygate checks every transaction itself.** A signer that signs
whatever it is handed is no safer than handing over the key. keygate runs
the same checks yieldmcp runs, from the same code: it decodes the
transaction, reads its lookup tables from the RPC its rules name, checks
every instruction (only Kamino's lending and Earn programs and the token,
compute budget, system and lookup-table programs; no token transfer,
approval or change of authority; no transfer out of the wallet; one
signer), simulates it and compares the wallet's balances before and after.
Anything that fails is not signed. A bug in yieldmcp, or a lie from
Kamino's API, does not get a bad transaction signed.

**Call 3: money leaves the wallet only through the owner.**
`keygate wallet export NAME` prints the key once, in the format wallet
apps import (base58 of the 64-byte secret key). It runs only when both
standard input and output are a terminal, and only after the owner types
the wallet's name again. Nothing an agent can call sends money out: no
keygate command builds a transfer, and the checks refuse one.

**Call 4: yieldmcp holds no key.** yieldmcp's `key_env` and the
`YIELD_KEY` secret are gone. The yield file names keygate's program and
the wallet; yieldmcp gets the address from `keygate wallet address NAME`
and each signature from `keygate wallet sign NAME`.

**Call 5: one process per signature, no server.** `keygate wallet sign
NAME` reads one request on standard input, writes one answer on standard
output and exits. There is no daemon to keep running and no placeholder
to hand over. keygate's gateway for API keys is unchanged.

**Call 6: one copy of the checking code.** The Solana decoder, the checks,
the RPC client and the HTTP client move from yieldmcp into keygate
(`keygate/src/wallet/`), which exports them as a module. yieldmcp imports
that module through a path dependency on `../keygate`, so both programs
check transactions with the same code. yieldmcp still checks before it
asks, so a refusal is explained in its own record, and keygate checks
again before signing.

## The rules

In keygate's rules file, next to the API-key sections:

```ini
[wallet:yield]
chain = solana
rpc = https://api.mainnet-beta.solana.com
markets = 7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF
vaults = HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E
max_cu_price = 1000000
rent_cap = 20000000
per_day = 8
```

| Key | Meaning |
|---|---|
| `chain` | `solana`, the only one. |
| `rpc` | The RPC keygate reads lookup tables from and simulates on. `http://` only for this machine. |
| `markets` | Kamino lending markets it may sign deposits to: addresses, or `any`. Default: Kamino's main market only. Withdrawals are signed from any market, vault or token, since they only bring money back; a stop still works after a list is narrowed. |
| `vaults` | Kamino Earn vaults it may sign deposits to: addresses, or `any`. Default: none (changed after the security review: anyone can make a vault, and its admin can allocate to a market of their own). `any` only when written. |
| `mints` | Tokens it may sign deposits of: mint addresses, or `any` (default). |
| `max_cu_price` | Highest compute-unit price, micro-lamports. Default 1000000. |
| `rent_cap` | Most lamports of new-account rent per transaction. Default 20000000. |
| `per_day` | Signatures per UTC day, counted from the log. Default 8. |
| `expires` | As for API keys: after it, nothing is signed. |

`markets` defaults to the main market, so a yield file with
`goal = higher_yield` that picks another market gets a refusal until the
owner adds that market here.

Stored keys are named `wallet-NAME` in the store. An API-key section's
name may not start with `wallet-`.

## Commands

| Command | What |
|---|---|
| `keygate wallet new NAME` | makes and stores a key; prints the address. Refuses if one is stored. |
| `keygate wallet address NAME` | prints the address. |
| `keygate wallet sign NAME` | one request on stdin, one answer on stdout (below). |
| `keygate wallet export NAME` | at a terminal only, after the name is typed again: prints the key once. |
| `keygate wallet remove NAME` | at a terminal only, after the address is typed again: removes the key. Says first that money left in the wallet is lost unless the key was exported. |

Every `new`, `sign` (signed or refused, with why), `export` and `remove`
is a line in keygate's log. The key is never in the log.

### sign

Request (one JSON object):

```json
{"transaction": "<base64 of the unsigned transaction>",
 "intent": {"kind": "klend_deposit", "market": "…", "reserve": "…",
            "vault": "…", "shares_mint": "…", "mint": "…", "amount": "1000000"}}
```

`kind` is `klend_deposit`, `klend_withdraw`, `kvault_deposit` or
`kvault_withdraw`; `amount` is a decimal string of base units (shares for
`kvault_withdraw`). The wallet, the compute price cap and the rent cap
come from keygate's rules, never from the request.

Answer: `{"ok": true, "signature": "<base58>", "transaction": "<base64 of
the signed transaction>"}`, or `{"ok": false, "why": "…"}` with exit 1.
keygate does not send the transaction; yieldmcp does.

## Limits

- **Same user, same machine**, as keygate's README says for API keys. A
  program running as the owner can run `keygate wallet sign` itself; the
  checks still apply to what it asks. On Linux the key is a file only the
  owner can read, which such a program can also read. The Keychain asks
  before giving the key to a program other than the keygate that stored it.
- **The rules are enforced on this computer, not on the chain.** Limits
  the chain enforces would need a smart-account wallet; not in this build.
- **Not a hardware wallet.** The key is in the system's store.

## After the security review (2026-12-17)

- The wallet commands use fixed paths in a normal build (the home folder
  from the user records, Windows' known folders) and ignore
  `KEYGATE_RULES`, `KEYGATE_LOG`, `KEYGATE_STORE`, `HOME`, `XDG_*` and
  `APPDATA`; `-Dtest-paths` builds, for the tests only, honour them. A
  wallet's rules file must belong to the user.
- `vaults` has no `any` default: no vault deposit is signed unless listed.
- A withdrawal's payout and a vault deposit's shares must go to the
  wallet's associated token account, and must arrive in the simulation;
  the program and sysvar positions in Kamino's instructions are pinned;
  a simulation answer must carry all four balance lists, covering every
  token account of the wallet's that the transaction writes.
- `export` and `remove` need the system's check that the owner is there
  (LocalAuthentication on macOS; Windows and Linux keep the terminal
  check, since their systems offer keygate no such check). On macOS the
  installed binary is signed ad hoc with the hardened runtime, so
  DYLD_INSERT_LIBRARIES can't put code into it.
- Log lines are added under a lock at the file's end; a sign holds a
  lock from counting `per_day` to its own line; `wallet new` never
  replaces a key.

## Tests

- keygate unit tests: making, reading and removing a wallet key in a
  temporary store; the rules parser for `[wallet:…]` sections; `sign`
  against a stand-in RPC with good transactions and each bad one (another
  program, a token transfer out, a second signer, another market, a
  compute price too high, a simulation that moves more than asked, a lookup
  table not owned by the lookup-table program, too many signatures today);
  the key is in no output and no log line.
- keygate smoke: `wallet new`, `address`, `sign` with a stand-in RPC, and
  `export` refused when not at a terminal.
- yieldmcp smoke: yieldmcp-sim plus a keygate built from `../keygate`
  with a temporary store, running deposits, withdrawals and a stop end to
  end with keygate signing.
- Nothing in any test uses the system's store or a real network.
