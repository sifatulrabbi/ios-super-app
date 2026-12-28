## Git and Github Guidelines

- Follow conventional git commits and instead of committing huge diff in one single line commit use multiple commits with explanations of that the commit truly contains.
- When opening PRs ensure the PR's description is simple and explains the PR's intent, risk level, anything else worth noting. PR description is not a dump yard to dump every single changes the PR contains. Keep the words in the PR's description under 300 words.

## Testing

- There is no hosted CI. Run `make verify` (Go checks and the ModuleKit package tests, no simulator) before every PR and again on `main` after every merge.
- Simulator tests are heavy. Run only the ones that make sense for the change, and never go wild:
  - The app's own tests (`iossuperappTests`) only when the change touches the app or iOS code, once per PR.
  - Automated UI tests (XCUITest) only for what the PR could break: pick the tests that touch the code you changed and list them in the PR. A Browser change runs the Browser's UI tests, not sign-in or PIN tests. Never run the full UI suite by default.
  - When a test fails, read why, fix it, and rerun only that test, once. No repeated runs (`-test-iterations`) and no reruns just to watch a test fail.
- One `xcodebuild test` at a time, and never while Sifatul is testing on the simulator: a test run clones the simulator and shuts the original down.
- Agents may check a change hands-on and take screenshots. Use T3 Code's built-in devices (`device_list`, `device_open`, then the `agent-device` CLI) when they are available; otherwise use the Mac's simulator directly. Check only what the change touches, and never while Sifatul is testing on the simulator.
- Sifatul still does the final live test before a merge. Finish every simulator run first, then hand over what you checked and a short checklist of what to test.

## Identifiers

- Use canonical, uppercase, 26-character ULIDs for new app installation IDs and Go-generated device and request IDs; use the same format when the Swift client is built. Store them in SQLite `TEXT` columns so the schema stays compatible with 128-bit identifiers.
- Normalize case at input boundaries. Treat client installation IDs and server device IDs as identifiers, not authentication credentials or proof of a physical device.

## Linear habits

- Keep the working linear issue in sync; change statues todo->in progress-> in review, etc; post comments on any decisions, scope changes, significant findings, etc.
- If no linear issue is attached and the user is giving you a task to work on propose to the user if a linear issue for that task should be prepared.
