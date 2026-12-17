# harness: a money persona beside the butler

Written on 2026-12-17 by the Windows session, so that the Mac session has
what was decided. The owner asked for this persona on 2026-12-15. **Nothing
of it is built, and this note is not a full design.** It has two parts
that must not be mixed up: what the owner decided, and what the Windows
session proposed and the owner has not yet confirmed.

It waits until the Twilio entry is in (2027-01-25) unless the owner says
otherwise.

## What it is for

A second persona of harness, beside the butler, that looks after an amount
of the owner's money and tries to grow it in onchain yield products.

## Decided by the owner (2026-12-15)

1. **Yield products only.** Lending and yield products onchain: Kamino,
   Exponent, Morpho, Pendle and the like. No trading of stocks or of
   crypto, at least at the start.
2. **A wallet of its own.** The persona has its own wallet. The owner
   moves in only as much as they agree to, so what can be lost is what is
   in that wallet and no more.
3. **The owner approves.** By default the agent proposes and the owner
   says yes or no. Signing on its own is opt-in.
4. **Kamino first.**
5. **It also watches and reports.** Beyond holding positions, the persona
   researches and monitors onchain products widely, and tells the owner
   when it thinks money should go in or come out, with its reasons.

## Proposed by the Windows session, not confirmed

Each of these is open until the owner says so.

1. **Chain and first product:** Solana, with Kamino lending as the first
   and only product at the start.
2. **Pendle later.** Buying a PT is a swap, which is closer to trading
   than a deposit is. It needs its own decision.
3. **Limits in code, outside the model.** The model proposes; code it
   cannot change decides what may be signed:
   - a list of the contracts that may be called, and nothing else;
   - a cap on one action and on the wallet's total exposure to one product;
   - no borrowing and no leverage.
4. **Withdrawals go to one address.** The owner's own address is fixed at
   setup. The persona can send money nowhere else, and changing the
   address is the owner's act, outside the chat.
5. **A record.** Every proposal, the owner's answer, what was signed and
   what came of it are kept, in the signed log harness already has.
6. **Signing on its own, when turned on,** stays inside the same limits
   and is for the listed actions only (a deposit into, or a withdrawal
   from, a listed product).

## How it fits what harness has

Not designed yet; these are the pieces it would stand on.

- The gate already asks before guarded actions and marks money tools so
  that a person is asked every time (`harness/src/mcp.zig`). Proposals and
  approvals would go through it.
- The signed log and receipts would be the record.
- The wallet and the chain calls would be a companion program of their
  own, as paymcp is for billing, so that the key never passes through the
  model or the conversation.
- The watching part is a scheduled job that reads public data and writes
  to the owner. It moves nothing.

## Open questions

1. Where the key lives and what signs: a hardware wallet the owner
   confirms on, a key in the system store, or a signer with limits of its
   own onchain. This decides how much the limits in code are worth.
2. What "propose" looks like to the owner: which numbers, which risks,
   and how a proposal goes stale.
3. What the persona does when a product it holds changes for the worse
   and the owner does not answer.
4. Which sources the research part may read, and how what it reads is
   kept from becoming an instruction.
5. **The law.** Telling a person which product to put money into may be
   regulated investment advice in the EU. For the owner's own money on
   their own computer this is their own decision. Before anyone else gets
   this persona, it needs a real answer.

## Rules for building it

- Test networks and stand-ins only. No real transaction is signed or sent
  by a session.
- No session holds or sees a key or a seed phrase.
- No session picks the product the owner's money goes into.
- No wallet address and no amount goes into this repository.
