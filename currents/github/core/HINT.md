GitHub's `reason` (the observation kind) says why the user follows a thread, and it stays the same
for every later event on that thread. A `mention` or `review_requested` observation can be ordinary
follow-up activity, not a new request.

Use the payload instead:

- `mentionsYou: true` means the latest comment @-mentions the user.
- `latestByYou: true` means the user made the latest comment, so they have already responded.
- `latest` holds the latest comment's author and text (null when there was none).
- `labels` lists the issue's or PR's labels, when known. They say which area or kind of work it is
  (`app`, `bug`), not who should act.
- `state` is `open`, `closed` or `merged`, when known. A merged or closed PR needs no review and no
  fixes, and a closed issue needs no reply. Create nothing for one unless someone asks the user
  something new there. `wash_out` a floating item for it, and `suggest_done` a kept one that was
  about reviewing, fixing or landing it ("The PR was merged").
- `answered` means the user has dealt with the latest activity: `approved` or `reviewed` (they
  submitted a review since, and no new review was asked of them) or `thumbs_up` (their latest
  comment has a 👍 in it). That counts as done. Create nothing, `wash_out` a floating item for the
  thread, and `suggest_done` a kept one ("Approved the PR", "Replied 👍 to Claude's review").

Automated reviews (`latest.review`, from Claude's GitHub app or another bot):

- Only critical findings are worth an item. `latest.review.critical` holds them. When it's null,
  create nothing, whatever the review lists as important or suggested, and `wash_out` a floating
  item that was made from a bot review of that PR ("Address Claude review findings on …"). Leave an
  item that's about something a person asked.
- The review @-mentions the user in its status line ("Claude finished @orta's task"). That isn't a
  request, and the current has already left it out of `mentionsYou`.
- Title it by the finding and what the PR is about, not its number: "Review the critical security
  finding on the achievements PR", not "Address Claude review findings on acme/app#6182".

Other kinds:

- `author`: the user opened the PR or issue.
- `ci_activity`: usually a failed Actions run the user triggered.
- `subscribed`: the user is watching the repo, and is rarely worth an item.
