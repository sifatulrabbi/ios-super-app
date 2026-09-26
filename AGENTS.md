## Git and Github Guidelines

- Follow conventional git commits and instead of committing huge diff in one single line commit use multiple commits with explanations of that the commit truly contains.
- When opening PRs ensure the PR's description is simple and explains the PR's intent, risk level, anything else worth noting. PR description is not a dump yard to dump every single changes the PR contains. Keep the words in the PR's description under 300 words.

## Identifiers

- Use canonical, uppercase, 26-character ULIDs for new app installation IDs and Go-generated device and request IDs; use the same format when the Swift client is built. Store them in SQLite `TEXT` columns so the schema stays compatible with 128-bit identifiers.
- Normalize case at input boundaries. Treat client installation IDs and server device IDs as identifiers, not authentication credentials or proof of a physical device.

## Linear habits

- Keep the working linear issue in sync; change statues todo->in progress-> in review, etc; post comments on any decisions, scope changes, significant findings, etc.
- If no linear issue is attached and the user is giving you a task to work on propose to the user if a linear issue for that task should be prepared.
