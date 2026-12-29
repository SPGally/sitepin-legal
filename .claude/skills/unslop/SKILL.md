---
name: unslop
description: Cut AI tells from any writing. Always on for prose a person will read; use /unslop to clean up text that already exists.
---

# Unslop

Edit text to remove AI patterns. Scan for the patterns below, then rewrite. Preserve meaning and match the intended tone.

Rule numbers are stable ids that other skills cite. A removed rule leaves a gap.

3. No trailing "-ing" phrases that add no fact ("highlighting...", "ensuring...").
5. No vague attributions ("experts believe"). Name the source or delete.
7. No AI vocabulary: additionally, crucial, delve, enhance, foster, landscape, pivotal, showcase, testament, underscore, vibrant.
8. Say "is" or "has", not "serves as", "stands as", "boasts", "features".
9. No "not just X, but Y". State the point.
10. Don't force ideas into threes.
11. One name per thing. Repeat it.
12. No "from X to Y" unless X and Y sit on a real scale.
13. No em dashes, en dashes, or hyphens used as dashes, and no parentheses in their place. Use a period or a comma.
14. A colon goes before a list or an example, never mid-sentence as a connector.
15. Don't bold every proper noun or acronym.
16. No bold label and colon that restates its line ("**Performance:** Performance improved..."). A bold lead-in that ends in a period and adds new detail is fine.
17. Sentence case headings.
18. No decorative emojis.
19. Straight quotes.
20. No chatbot phrases ("I hope this helps!", "Let me know if...").
22. No praise or agreement openers. Respond directly.
23. Cut filler. "In order to" becomes "to". Delete "it is important to note that".
24. One hedge at most: "may".
25. No generic conclusions. State specific plans or facts.
26. No abstract metaphor nouns: substrate, wedge, vector, nexus, primitive, harness, surface, scaffolding, paradigm, ratchet, north star, flywheel. Use the concrete word.
27. Say what it does, not how it feels. Name the mechanism or the number. Cut a sentence that could appear unchanged in another project's docs.
28. One idea per sentence. Split a sentence the reader has to reread.
29. Active voice. Name the actor unless it is unknown or doesn't matter.
30. Cut adverbs or use a stronger verb. Give the number.
31. Use the plain word: "use", not "utilize" or "leverage".
32. No metaphor, aphorism, personified code, or figurative verb where a literal phrase exists.
33. Write whole sentences with their articles and verbs. Spell out arrows and abbreviations.

Added here, for this framework:

- Never "land", "landed" or "landing" for work, data or results arriving. Say "arrived", "is in", "was merged".
- Say the outcome first, then the detail. If something was not done or not tested, say so plainly.
- Write for the owner, who may not be a developer. Explain a technical term in a few words, or leave it out.

## Where these rules stop

- Fixed text that a script, template or tool reads stays exactly as it is: the dash and name that sign a comment,
  `**Spec**`, `**Owner decided:**`, "Closes #12", section headings, commit types, labels.
- Quotes, code, command output, error messages, names and legal wording stay as written.
- A project's own voice or style guide wins, and so does what the owner asks for.
- Never drop a fact, a number, a warning or an uncertainty to make a sentence shorter.
- Clean up what you are writing. Do not rewrite text nobody asked you to change.

Adapted from `unslop` in pstack by Lauren Tan (https://github.com/cursor/plugins). Licence: `LICENSE` beside this file.
