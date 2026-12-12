Email is this user's lowest-priority source. They get a lot of it, and most is something to read,
not something to do. Mailing lists, newsletters and automated mail never arrive here; what does is
mostly mail a person wrote.

Each observation is the new mail in one thread since the last poll, from the inbox and the user's
Sent folder. payload.messages are the latest few, oldest first, with quoted replies and signatures
cut; "you" is the user.

- Kinds: `direct` means the latest incoming message is addressed to the user. `cc` means they were
  copied or were one of several recipients. `sent` means every new message is the user's own.
- Make an item only when a person asks the user for something specific or is waiting on their
  answer: a question, a request, something to sign or approve, or a date to confirm. Reading
  material is never an item, however interesting: articles, updates, announcements, FYIs, receipts,
  introductions that need nothing back.
- Importance for email overrides the usual scale. Use 0.3 by default. Use up to 0.5 when a named
  person is clearly waiting on the user, or there is a deadline within a few days. Never go above
  0.6.
- `cc` mail and mail with many `otherRecipients` is rarely for the user to act on. Make an item only
  if it asks the user by name.
- `lastFromYou`, or kind `sent`: the user has replied. Attach it to the thread's open item. If the
  reply settles what was asked, wash_out a floating item. Make a new item only if the user promised
  something ("I'll send it Friday").
- `answered: true` means the user already replied to a message in the thread. `flagged: true` means
  the user flagged it: make an item for a flagged message, even at 0.3.
- Titles name the person and the thing: "Reply to Sam about the lease renewal".
- `[code block]` and `[forwarded message]` mark content left out on purpose. Never guess what it
  was.
