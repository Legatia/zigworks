# Calls: the agent phones someone for its owner

2026-12-02. Third piece of the "Reach" line, after blemcp and smsmcp.
**Nothing here is built.** This spec holds the rules as checked today, the
choices that follow from them, and the one decision that is the owner's
before any code is worth writing.

Choices I made without asking are marked **Call**.

## What it is

The owner asks; the agent places one ordinary phone call from the owner's
own number to a business or a person the owner already deals with: book a
table, confirm Thursday with the plumber, ask a shop when it closes. A
synthetic voice speaks, speech recognition listens, the agent reports what
was agreed. One call at a time, started by the owner. No marketing, no
lists of numbers, no calls nobody asked for.

## The rules, as checked on 2026-12-02

Checked by reading the legal text or a regulator's page where it would
load, and law-firm summaries where it would not. This is not legal advice,
and the list of what could not be verified is at the end.

**European Union.** The AI Act's Article 50 has applied since 2 August
2026. Article 50(1) binds the provider of the system, which is us: the
person called must be told they are talking to an AI, at the latest at the
first interaction, unless that is obvious. The Commission's guidelines of
July 2026 (not binding) put agents inside this and, by a law-firm summary,
expect the agent to say on whose behalf it acts. A private person using the
system for personal purposes is not a "deployer" and carries no duty of
their own. A cloned voice of a real person would bring in Article 50(4);
a generic synthetic voice does not.

**Slovenia.** The Electronic Communications Act (ZEKom-2, Article 226)
requires consent for automated calling systems only for direct marketing.
The Criminal Code (KZ-1, Article 137) punishes secretly recording what was
said to you only with intent to misuse it. Nothing from AKOS or the
Information Commissioner on AI voice calls was found.

**United Kingdom.** The automated-call rule (PECR regulation 19) covers
recorded direct-marketing messages. A single interactive call that sells
nothing is outside it. No AI-disclosure rule for calls was found.

**United States.** An AI voice is an "artificial voice" under the TCPA
(FCC, February 2024).
- To a **mobile number**: prior express consent of the person called is
  required, with no exemption for non-commercial calls. For a call that
  sells nothing the consent may be oral, and someone who gave the caller
  their number has generally consented to calls about that matter.
- To a **home landline**: non-commercial calls are exempt, up to three in
  thirty days per line.
- To a **business landline**: no consent rule, but many tradespeople's
  "business" numbers are mobiles.
- Every artificial-voice call must say who is calling at the start and give
  a number to call back.
- The FCC's AI-specific disclosure rules of 2024 are a proposal, not law.

**Recording and transcripts.** This is the larger risk.
- Germany (§201 StGB): recording someone's spoken words without
  authorisation is a crime, with no "intent to misuse" condition.
- United States: nine or more states need every party's consent to record
  (California, Florida, Illinois, Maryland, Massachusetts, Montana, New
  Hampshire, Pennsylvania, Washington). In California, live transcription
  through a third-party speech service is being litigated as recording.
- GDPR's household exemption plausibly covers the owner. It does not cover
  whoever runs the speech recognition.

## What follows (all **Call**)

1. **The first sentence is fixed and cannot be turned off:** "This is an AI
   assistant calling on behalf of NAME." It is spoken by the tool, not
   composed by the model. The owner's callback number is given in the call.
2. **Asked "are you a robot?", the answer is yes.** Also fixed in the tool.
3. **A generic synthetic voice.** No voice cloned from the owner or anyone.
4. **Only listed contacts, by name,** as in smsmcp: the agent never
   supplies a number. A person is asked before every call; there is no
   `ask = false` for calls.
5. **Numbers that are never called:** emergency numbers, premium-rate
   numbers, short codes.
6. **United States numbers are refused** unless the contact's entry says
   the owner has that person's consent (`us_consent = yes`, the owner's
   statement, written to the log). **Call:** no line-type lookup; every US
   number is treated as a mobile.
7. **No audio is kept.** Speech recognition runs on the live audio and the
   audio is dropped.
8. **Notes are announced.** The opening line continues: "I will take notes
   of this call for NAME." If the person objects, the agent stops taking
   notes or ends the call. Notes are the owner's file, like the SMS log.
9. **At most three calls in thirty days to one number**, and one call at a
   time. "Don't call again" removes the contact from the file's callable
   list until the owner puts it back.
10. **Never silent.** If the agent cannot go on, it says so and ends the
    call.
11. **Nothing is sold.** The tool's description forbids offers; this is a
    rule for the model, and the allowlist is what actually limits it.

## How a call would be carried: the owner's decision

A call needs live audio in both directions. That is what texts did not
need, and it is why this is not built. There are two ways, and each needs
something only the owner can do.

**A. Through the iPhone, on this Mac.** The Mac can place the iPhone's
calls. Getting the agent's voice into the call and the other person's voice
out needs a virtual audio device, which is a system driver to install, and
pressing the system's "Call" button needs the Accessibility permission.
- For: the owner's real number, no account, no cost per minute.
- Against: a driver from a third party on the owner's Mac; the Mac must be
  awake and near the phone; driving a system dialog is fragile; I cannot
  test any of it without those permissions.

**B. Through a telephony provider.** A service places the call and streams
the audio to us.
- For: built for exactly this, testable against the provider's test
  numbers, works with no Mac nearby.
- Against: an account and a cost per minute; the call comes from the
  provider's network, showing the owner's number only after the provider
  has verified it; the audio passes through the provider, who then
  processes the other person's voice (a contract and a privacy notice are
  needed); it is the opposite of "nothing goes through a service".

**My recommendation: B for a first version**, because it can be built and
tested honestly, with A kept as the direction that matches the lab's
"devices people already own" line. Either way the speech side reuses what
harness already has for voice.

## What I could not verify

- The text of the 2026 amending regulation and of the Commission's final
  Article 50 guidelines, including their wording on phone calls.
- Whether Article 50(2)'s machine-readable marking has any meaning for
  audio on a phone line.
- Slovenian law against the official texts (commercial mirrors were read).
- Whether German law treats transcription without stored audio as
  recording.
- UK recording law from primary sources.
- Any mobile operator's terms on software placing calls from a
  subscriber's number.
- US state laws beyond California and Utah.

## Sources read

- AI Act, Article 50: artificialintelligenceact.eu/article/50
- 47 CFR 64.1200 (TCPA rules): law.cornell.edu/cfr/text/47/64.1200
- FCC proposal on AI calls, Federal Register, 10 September 2024
- PECR regulation 19: legislation.gov.uk/uksi/2003/2426/regulation/19
- §201 StGB: gesetze-im-internet.de/stgb/__201.html
- KZ-1 Article 137 and ZEKom-2 Article 226 (mirror: racunovodstvo.net)
- Goodwin (August 2026) and Sidley on Article 50 and the amending
  regulation; Bloomberg Law on all-party consent states
