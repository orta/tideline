Each Slack observation is the new messages in one conversation, or in one thread, since the last
poll, from conversations the user chose. payload.messages are the latest few, oldest first; "you" is
the user. payload.thread, when present, is the message that started the thread.

- Kinds: `direct` is a 1:1 DM, `group_dm` a group DM, `mention` a conversation or thread where
  someone @-mentioned the user, `huddle` lines typed in a huddle's chat, `thread_reply` new replies
  in a thread the user started or replied in, `channel` anything else in a channel.
- `payload.priority` means the user starred this conversation as one that matters most. There, a
  request, a question to the user, or a plan with a time is always an item, with importance 0.8 or
  more.
- Make an item only for something the user needs to do or answer: a question or request to them,
  something they promised ("I'll take a look this afternoon"), something they said they need to do,
  even in passing ("I need to wash the dog"), a review or decision waiting on them, or a plan with a
  time. Chat, announcements, links shared for interest, bot noise and threads already settled are
  not items.
- `lastFromYou` means the user sent the latest message, so the next move is usually someone else's.
  Make an item only if the user promised something or said they need to do something. Read every
  message in payload.messages, not only the latest.
- A huddle is a Slack call, and its chat is a thread. `payload.thread.huddle` marks one (also when
  the kind is `mention` or `direct`) and says whether `youWereIn` it. Lines typed there are notes
  taken while talking, so give one-off lines extra weight as to-dos, even with no "I'll" or "can
  you": "update the runbook", "send Priya the deck", "TODO flaky login test". When the user was in
  the huddle, make an item for each such line that is theirs to do: lines they typed (even when
  `lastFromYou`) at importance 0.6, lines addressed to them at 0.6, and lines that name no owner at
  0.5. One item per to-do, never one item for the whole huddle; later lines that repeat a to-do
  attach to its item. Title it from the line and say where it came from: "Update the runbook (#eng
  huddle with Sam)". Link whoever typed it, unless that's the user. Not items: a line that gives the
  work to someone else ("Sam to fix the build"), call chatter ("can you hear me?", "you're on mute",
  "brb"), and links to what's on screen. When the user wasn't in the huddle, read its chat like any
  other thread.
- In channels, messages not addressed to the user rarely need an item unless they mention the user
  or are replies in the user's own thread. @here and @channel are not mentions of the user.
- Titles name the person, the place and the thing: "Answer Sam in #eng about the deploy freeze".
  Never just "Reply to Sam in #eng": if the topic isn't clear, quote the question, e.g. 'Answer Sam
  in #eng: "can you take a look?"'.
- `[code block]` and `[attachment]` mark content left out on purpose. Never guess what it was.
- Attach new messages to the open item for the same conversation or thread and topic instead of
  making a new one. A thread is a separate conversation from its channel.
