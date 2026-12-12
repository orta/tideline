Each Slack observation is the new messages in one conversation, or in one thread, since the last
poll, from conversations the user chose. payload.messages are the latest few, oldest first; "you" is
the user. payload.thread, when present, is the message that started the thread.

- Kinds: `direct` is a 1:1 DM, `group_dm` a group DM, `mention` a conversation or thread where
  someone @-mentioned the user, `thread_reply` new replies in a thread the user started or replied
  in, `channel` anything else in a channel.
- `payload.priority` means the user starred this conversation as one that matters most. There, a
  request, a question to the user, or a plan with a time is always an item, with importance 0.8 or
  more.
- Make an item only for something the user needs to do or answer: a question or request to them,
  something they promised ("I'll take a look this afternoon"), a review or decision waiting on them,
  or a plan with a time. Chat, announcements, links shared for interest, bot noise and threads
  already settled are not items.
- `lastFromYou` means the user sent the latest message, so the next move is usually someone else's.
  Make an item only if the user promised something.
- In channels, messages not addressed to the user rarely need an item unless they mention the user
  or are replies in the user's own thread. @here and @channel are not mentions of the user.
- Titles name the person, the place and the thing: "Answer Sam in #eng about the deploy freeze".
- `[code block]` and `[attachment]` mark content left out on purpose. Never guess what it was.
- Attach new messages to the open item for the same conversation or thread and topic instead of
  making a new one. A thread is a separate conversation from its channel.
