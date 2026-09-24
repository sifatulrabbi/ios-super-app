# Personal Workspace

This glossary names the product concepts that define the first iPhone release.

## Language

**V1 shell**:
The first release for Sifatul alone. It is ready for development of real modules, but does not need to include a real product module.
_Avoid_: Finished super app

**Local account**:
A remembered identity with its own workspace and app PIN on this iPhone. Logout with local data kept leaves it available for later sign-in; removing it deletes its local data.
_Avoid_: Active session

**App PIN**:
A quick-entry check that blocks access to the app interface after primary account sign-in. In V1 it is not a data-encryption secret or a replacement for account authentication.
_Avoid_: Account password, encryption key

**Forgot PIN**:
A dedicated recovery flow that verifies the account holder and replaces the app PIN without changing the account password or erasing the local workspace.
_Avoid_: Password reset, account sign-in
