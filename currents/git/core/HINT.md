Each git observation is one push the user made from a repository on this machine: the branch, the
repository (owner/repo when it's on GitHub), and the user's own commits in it, oldest first in
payload.messages. Diffs and code are never included.

- A push is the user's own work, never a request. Never create an item from a push.
- Pushes tell you what the user has finished. Compare each push with the open items:
  - A kept item the push plainly finishes: `suggest_done`, with a reason that quotes the commit,
    e.g. `Pushed "Fix retry on 502" to acme/app`. The commits must do what the item names, in the
    same repository: the fix for the bug it's about, the change a review asked for, the feature it
    names. A push to the branch of the PR an item is about counts when the commits finish what was
    asked there. The user confirms, so suggest only when the match is clear.
  - A floating item the push resolves: `wash_out`, with the same kind of reason.
  - Progress isn't done: "WIP", "part 1", "address some comments" or a push that covers only part of
    an item finishes nothing.
- Never attach_evidence a push to an item, rescore an item, or link people because of a push.
- `newBranch` means the branch was pushed for the first time. Branch names often name the work
  (`orta/fix-retry`).
