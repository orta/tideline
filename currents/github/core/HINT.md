GitHub's `reason` (the observation kind) says why the user follows a thread, and it stays the same
for every later event on that thread. A `mention` or `review_requested` observation can be ordinary
follow-up activity, not a new request.

Use the payload instead:

- `mentionsYou: true` means the latest comment @-mentions the user.
- `latestByYou: true` means the user made the latest comment, so they have already responded.
- `latest` holds the latest comment's author and text (null when there was none).

Other kinds:

- `author`: the user opened the PR or issue.
- `ci_activity`: usually a failed Actions run the user triggered.
- `subscribed`: the user is watching the repo, and is rarely worth an item.
