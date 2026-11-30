Do not add comments to code. The codebase is the only memory workers should rely on, so intent must live in the code itself.
- If you feel the need to explain something, fix it instead: clearer names, smaller functions, better types, or a test that pins the behavior.
- If a constraint must not be broken, enforce it with a type, test, lint rule, or CI check, not a comment.
- Only exception: a short comment about something we cannot change (external API quirk, platform bug, third-party behavior).
- Do not add TODOs, change logs, or "why I did this" notes in code. Put those in the PR description.
