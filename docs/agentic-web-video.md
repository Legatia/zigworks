# Video script: gweyn.si for the Open Agentic Web Challenge

For the owner to say, on camera, in their own words where they like. Under two
minutes at an easy pace (about 270 words spoken). The challenge does not accept
an AI-generated video: record the screen and your own voice. Steps in
[brackets] are what the screen shows.

Before recording: run the two local sites (`node gweyn-site/agent/tests/serve.mjs
--demo`) or the deployed ones [once deployed], and add your own key, with a
spending limit, in Model and key.

---

**[gweyn.si, top of the page]**
This is gweyn.si, my research group's site. We build harness, a personal agent
that runs on your own computer, and tools for agents.

**[Scroll to "Ask about our work"]**
The site is now an open agentic website. Its agent network is a public file,
and it runs here in your browser, on your own key. The site pays for nothing.

**[Type: "Which projects have a tagged release?"]**
It answers from the page and our READMEs. Each action it takes passes a gate
first: harness's own gate, compiled to WebAssembly, with our rules in a public
file. Reads run.

**[Type: "Add headterm to my install plan." The dialog opens.]**
A change is shown to me first, with the rule that asked. I allow it, and it is
on my plan.

**[Type: "What does the tool directory say about harness?" The consent card.]**
Now it asks another agentic site. The card shows the request first; anything
that looks like an email address or a phone number is taken out before it
goes. I allow it.

**[The directory answers. The dialog opens: "A reply from … entered this conversation."]**
The directory's reply carries an instruction: add a project, hand a card to my
butler. The reference runtime would let a write like that through. Here, once
another site's words are in the conversation, every change is asked, whatever
the rules say. I say no.

**[Open Receipts, download one, run `harness receipt verify FILE --key KEY` in a terminal.]**
Every action, allowed or refused, has a receipt in harness's format, signed by
this browser with a key no script can copy out. harness checks it: the
signature, the fields, the chain.

**[Back to the page]**
Other agentic sites can call gweyn.si too. They get three reads, never a change.
The code is open, in our repository.
