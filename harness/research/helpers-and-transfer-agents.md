# Specialist helpers under Alfie, and the "AI-native transfer agency" request

2026-12-06. Research only, nothing built.

The owner: "I think it is an interesting request, might be too early but
still it is useful for us. Main Alfie doesn't change, but he might need
extra helpers under him for certain things. Do research."

The request: on 4 Dec 2026 Katie Jacobs Stanton (founder and GP of Moxxie
Ventures) posted on X asking someone to build an AI-native transfer agency
to replace dealing with Computershare, and offered to pay. Aileen Lee
(Cowboy Ventures) replied that they had looked for a better way for years
and that "Chasm" is getting public companies to switch. Jared Friedman of
YC quote-posted it on 5 Dec as a request for startups; it is not on YC's
official list.

Method: five web researchers (the industry, new entrants, regulation, the
shareholder's side, business models), each checked by a second agent that
tried to refute the load-bearing claims, plus one read of this repository.
Facts below are the checked versions. Sources are at the end.

## The answer in short

- **Becoming a transfer agent: no.** It is a regulated institution, the
  market is crowded as of this month, and the barrier is insurance,
  history and issuers that rarely switch, not software.
- **Selling the harness to transfer agents: not now.** What regulators now
  ask of firms using AI (logged actions with who and when, human review
  points, oversight of automated steps) is what the gate and receipts do.
  But there are few buyers, the large ones build their own, a competitor
  already sells there with SOC 2 Type II and on-premises hosting, and we
  have neither SOC 2 nor several people with roles.
- **A helper under Alfie: yes, and it is the useful part.** Not a
  "Computershare bot" but a clerk for long cases with institutions
  (transfer agents, banks, insurers, pension funds, offices). Estates are
  the main use. harness already has the helper machinery; what it lacks
  is a record for a case that runs for weeks, reading documents that come
  in, and tasks only the owner can do.
- **"Too early"?** For a transfer agency it is the opposite: the field
  filled up in 2026. For the helper it is not early: most pieces exist.

## What a transfer agent is, and why Computershare is the complaint

A transfer agent keeps a company's official register of shareholders
(for people who hold in their own name, not through a broker): issuing,
cancelling and transferring shares, DRS book entry, paying dividends,
running reinvestment and employee share plans, mailing proxies to
registered holders, replacing lost certificates, and handing dormant
accounts to the state (escheatment).

- **Small and concentrated.** 327 registered US transfer agents
  (30 June 2026). The top 10 hold about 82% of individual shareholder
  accounts and serve companies worth about 98% of US market cap. 143 of
  the 253 that filed an annual report for 2025 handled fewer than 1,000
  transfers.
- **Computershare is the largest.** FY26 (to 30 June 2026): Issuer
  Services revenue $1.31bn, of which the US $753m (including interest
  earned on client cash). It says it serves 58% of the S&P 500 and
  16.5m US shareholder accounts. Its accounts worldwide fell from 38.4m
  (FY22) to 33.9m, while fees paid by holders and brokers rose from
  $228m (FY24) to $273m (FY26).
- **The complaints are about access and paper:** long phone waits,
  failed logins and identity checks, slow postal processing, estate work,
  fees. Its global Trustpilot listing is 1.6 from 1,865 reviews (the UK
  listing is 3.6, so this is not a US-only score).
- **Issuers rarely switch.** The SEC calls it a holdup problem: records
  are costly to move. Its proposal would make the old agent hand over
  records within 15 days.
- **A cautionary case:** Georgeson, a Computershare affiliate, settled
  with Maryland in July 2025 ($2.25m penalty plus about $750k
  restitution) for charging 10 to 20% of share value to reconnect "lost"
  holders without saying Computershare would do it for free.

## Who is already building it

- **Chasm: not identified.** No SEC filing, no Cowboy Ventures portfolio
  page and no press match a transfer agent of that name. Probably in
  stealth or under another legal name.
- **Vinyl Equity** (Chicago, SEC-registered since January 2024) is the
  closest match: cloud-native, marketed an AI "copilot" at its 2025 seed
  (its site no longer mentions AI), raised an $11.5m seed and a $20m
  Series A (June 2026). Listed companies have moved to it from
  Computershare and Equiniti (Black Stone Minerals, Ovid Therapeutics,
  One Stop Systems). Morgan Stanley agreed to buy it on 9 Nov 2026,
  closing expected Q1 2027. Its CEO answered Katie's post.
- **Big entrants:** Fidelity Stock Transfer (launched January 2025, offers
  digital checks instead of medallion stamps); Bullish buying Equiniti for
  $4.2bn (May 2026, closing January 2027); Securitize, now public, with
  tokenization deals with Computershare and Continental.
- **Incumbents' AI is internal:** document sorting, routing, help for
  call-centre staff. None runs an agent that resolves a holder's request
  from start to finish.
- **Vertalo** exposes transfer-agent functions to AI agents over MCP, for
  private offerings.

## What it would take to be one

- **Registration** under Exchange Act 17A(c) on Form TA-1 is quick (the
  SEC has 30 days by rule). A helper that acts only for its owner is not
  a transfer agent (section 3(a)(25): a transfer agent acts for the
  issuer), so it needs no registration.
- **The real barriers:** serving listed companies needs DTC FAST and DRS
  status, which needs at least $10m of insurance and prefers about six
  months of operating history; issuers choose at IPO and rarely switch.
  The SEC's own estimate of new compliance cost is modest (about $88k up
  front and $37k a year per agent), so cost is not the barrier;
  distribution is.
- **The rules are changing.** On 1 Sep 2026 the SEC proposed the first
  full rewrite in about 40 years (Release 34-106246, comments closed
  3 Nov 2026, not final): posting within one business day, a written
  compliance program approved by the board each year, an audit trail
  recording who accessed or changed what and when, records to a new agent
  within 15 days, holders inactive after 18 months getting two notices,
  and a blockchain allowed as the official register. It says agents using
  AI must keep oversight of it, and asks whether SOC 2 should be required.
- **Regulation S-P** (2024 amendments) now covers all transfer agents;
  both compliance dates have passed.

## The helper's work: one share case, who does what

Computershare's US online terms (18 Apr 2024) ban robots and automated
access without written consent, and make login details personal. There is
no shareholder API and no way to authorise a delegate online (only a
read-only route for "data aggregators" the holder connects). harness's
own design agrees: logins are the agent's own accounts, never the
owner's. So the helper never logs in as the owner; it works from the
owner's mail, documents and the phone, and the owner does the steps that
need them.

| Task | Alfie and the helper | The owner | A third party |
| --- | --- | --- | --- |
| Move DRS shares to a broker | Gather the account number and details, prepare the broker's request, follow it up | Start it at the broker (name and tax ID must match) | The broker pulls the shares; its surety stands in for the medallion stamp |
| Inherited shares | Build the packet: transfer form, affidavit of domicile or tax waiver, W-9, death certificate; checklist; track it | Sign; get the medallion stamp (or the $50 waiver plus ID copy under $10,000); post the originals | Bank or U-STAMP guarantor; notary for affidavits; court letters |
| Lost certificate | Find what is held, prepare the request, budget the bond (about 2 to 3% of value) | Sign the affidavit; pay the bond | Surety company |
| Keep accounts from going to the state | Read the dormancy letters in the mail, keep each account's last-contact date, remind before the deadline | Log in, vote or reply to reset the clock | |
| Proxy voting | Read the proxy from the mail, summarise it, propose a vote | Vote with the control number | |
| Address, bank details, W-9, tax forms | Collect tax forms from e-delivery mail; prepare the change | Make the change in Investor Center | |

Steps the law or the institution keeps for a person: wet signatures in
many cases, the medallion stamp (a notary seal is refused), notarised
affidavits, court letters, ID copies. Ways around the stamp are growing:
the under-$10,000 waiver, U-STAMP (a digital program recognised since
1 Oct 2025), and broker-started DRS moves, for which DTC approved an API
on 18 Nov 2026, live by 30 June 2027.

What fails: DoNotPay was fined by the FTC (2025) for selling a "robot
lawyer" it never tested against lawyers. The helper should prepare and
explain, never claim to give legal advice, and never charge a share of
recovered property (most states cap finder fees around 10%; Illinois
requires a detective licence).

## What harness has for helpers under Alfie

From a read of this repository (details with file and line references
were checked against the code):

- **`delegate`**: Alfie hands up to 8 tasks to helpers; each runs a named
  agent definition with a clean context and returns a short answer.
  `"later": true` makes it a job that runs after the turn.
- **Agent definitions** (`agents/NAME.md`): own instructions, model,
  tools, skills, limits, rules section `[agent:NAME]`, folder roles. The
  owner writes one by hand, or Alfie proposes one with `agent_save`
  (always asked when it widens anything).
- **Skills**: the procedure text, for example `skills/share-transfer`.
- **Errands**: one record carried from start to finish, shaped for "find
  a tradesperson, collect offers, book".
- **Workflows**: the only carrier built today that lasts more than 30 days
  (up to 365), able to wait on a mail trigger.
- **The one-chat rule holds.** A helper has no persona and no outbox; its
  report is retold by Alfie; each delegate call is filed in the Work
  topic. Helpers can never send, ask the owner, pay, use logins, or keep
  errands, so every contact and payment stays with Alfie on the gate path
  the owner sees. (`/agent NAME` in a topic would make a sub-bot; harness
  never sets that up.)

So a "share clerk" definition can be written today. What it cannot do is
carry a case over weeks.

## What harness lacks

| Gap | Why | Already designed? | Size |
| --- | --- | --- | --- |
| A case record lasting weeks or months: steps, who owes the next one (owner, institution, Alfie), reference numbers, deadlines, documents, letters, payments; shown on the topic card | Errands give up after 30 days, waits stop at 14 days, done needs a booking | Partly: fintech spec Part A, cases (`cases/PACK/ID/`, case.ini, evidence) | medium |
| Reading documents that come in: PDFs, scans, photos from Telegram or mail | `read_file` reads text only | Partly: fintech Part E (PDF and image to the model) | medium |
| Filling an institution's PDF form and producing a printable packet | Forms must be filled exactly; cover letter and checklist go with them | No (Part E only prints harness's own HTML) | medium |
| Tasks only the owner can do: sign, get the stamp, post the originals, each with a due date, reminders and a done that moves the case on | Today only an `ask_owner` that expires, a workflow approve step, or a diary entry | No; the topic card's Pending line is the place | small |
| Matching a reply (mail or letter) to its case; long waits; phone menus | Errands don't read replies; callmcp sends no keypad tones, so menus can't be passed | Partly | small |
| A fee tied to the case with a cap (bond premium, waiver fee) | A payment is not linked to an errand today | No | small |
| A record of the whole case: what was sent, each approval, each document's hash | Receipts cover one action | Partly: fintech Part A evidence and Part B approvals | small |
| Notes for one case that other runs don't read | Memory is one store, the owner's | A non-goal so far; workspace folders with roles work today | small |
| Sending letters by post | Nothing sends post | No. Simplest: the owner posts it and Alfie tracks the number through Deliveries | small to medium |

The case record is the piece everything else hangs on, and it is not
specific to shares: the same shape serves an insurance claim, a pension
transfer, a council permit or a bank dispute. Building it would also
advance the business directions on the site ("A front office for one
person"; the fintech packs use the same cases).

## Not confirmed

- What or who "Chasm" is.
- The X posts were read in the owner's browser (the main post and Aileen
  Lee's reply); the researchers could not fetch them.
- Computershare's UK and Australian online terms; whether Computershare
  would give written consent for an agent the owner authorises; whether
  its phone staff will deal with an assistant acting for the holder.
- Typical issuer fees, contract lengths and who signs at the issuer.
- Some UK and Australian figures: the researchers ran out of web searches
  near the end.

## Sources

- SEC, Transfer Agent Rules proposal, Release 34-106246, 1 Sep 2026:
  https://www.sec.gov/rules-regulations/2026/09/s7-2026-30 and fact
  sheet https://www.sec.gov/files/34-106246-fact-sheet.pdf
- SEC, Regulation S-P amendments, Release 34-100155, 16 May 2024:
  https://www.sec.gov/rules/final/2024/34-100155.pdf
- SEC order on DTC's DRS change, 18 Nov 2026:
  https://www.sec.gov/files/rules/sro/dtc/2026/34-106927.pdf
- Computershare Annual Report FY26 and results, Aug 2026:
  https://announcements.asx.com.au/asxpdf/20260811/pdf/072n2cpyp4ykny.pdf
- Computershare US Online Services Terms (Investor Center), 18 Apr 2024:
  https://cda.computershare.com/Content/007488c9-6816-4842-93f0-3f3abe87184c
- Computershare deceased transfer package (forms rev. 8/2025):
  https://cda.computershare.com/Content/b107c5b9-0a9d-400b-b401-917fdaa5e6a6
- Securities Transfer Association, STAMP and U-STAMP: https://stai.org/STAMP
- DTCC, How to Become a FAST Agent:
  https://www.dtcc.com/-/media/Files/Downloads/Settlement-Asset-Services/agent-services/How-to-Become-a-FAST-Agent-Guide.pdf
- EDGAR, Vinyl Equity transfer-agent filings:
  https://www.sec.gov/cgi-bin/browse-edgar?company=vinyl+equity&owner=exclude&action=getcompany
- Morgan Stanley to acquire Vinyl Equity, 9 Nov 2026 (Ledger Insights):
  https://www.ledgerinsights.com/morgan-stanley-buys-transfer-agent-vinyl-equity-as-a-tokenization-building-block/
- Vinyl Equity $20m Series A, 9 Jun 2026:
  https://www.vinylequity.com/post/we-raised-20m-to-modernize-the-ipo-tech-stack
- Bullish to acquire Equiniti, 5 May 2026:
  https://www.siris.com/news/siris-announces-sale-of-equiniti-to-bullish
- Georgeson consent order (FINRA BrokerCheck):
  https://files.brokercheck.finra.org/firm/firm_46749.pdf
- FTC final order against DoNotPay, 11 Feb 2025: https://www.ftc.gov/node/87474
- StackAI for transfer agents, 4 Dec 2026:
  https://www.stackai.com/solutions/transfer-agents
- Computershare, its approach to AI:
  https://www.computershare.com/ca/en/insights/transfer-agent-services/computershare-approach-ai
- YC Requests for Startups (Winter 2027): https://www.ycombinator.com/rfs
