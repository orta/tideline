Each Discord observation is the new messages in one channel, thread or DM, from ones the user chose.
payload.messages are the latest few, oldest first; "you" is the user. `replyTo` quotes the message a
line replies to.

- Discord reaches Tideline late. Messages are read from what Discord loaded when the user opened the
  channel (`payload.seenAt`), so they can arrive hours after they were sent. The user had the
  channel open at `seenAt`, so they've seen these messages, and may already have answered in a
  message Tideline hasn't got yet. When a later observation for the same channel shows the user
  answered or did the thing, rescore its item down.
- Kinds: `direct` is a 1:1 DM, `group_dm` a group DM, `mention` a channel or thread where someone
  @-mentioned the user or replied to one of their messages, `thread_reply` new messages in a thread
  the user started or posted in, `channel` anything else.
- `payload.priority` means the user starred this channel as one that matters most. There, a request,
  a question to the user, or a plan with a time is always an item, with importance 0.8 or more.
- Servers are often large communities, mostly chat. Make an item only for something the user needs
  to do or answer: a question or request to them, something they promised ("I'll look tonight"),
  something they said they need to do, a review or decision waiting on them, or a plan with a time.
  Chat, banter, announcements, links shared for interest, bot output and settled threads are not
  items. In a channel, a message not addressed to the user rarely needs an item. @everyone, @here
  and @role are not mentions of the user.
- `lastFromYou` means the user sent the latest message, so the next move is usually someone else's.
  Make an item only if the user promised something or said they need to do something. Read every
  message in payload.messages, not only the latest.
- Titles name the person, the place and the thing: "Answer ned in #big-crossword about solver
  counts". Never just "Reply to ned": if the topic isn't clear, quote the question.
- `[code block]`, `[spoiler]` and `[attachment]` mark content left out on purpose. Never guess what
  it was. "a channel" means Tideline hasn't learned the channel's name yet.
- Attach new messages to the open item for the same channel and topic instead of making a new one. A
  thread is a separate conversation from its channel.
- `forum_post` is a post in a forum the user chose (`payload.thread.forum`), such as a #feedback
  forum where people report bugs and make suggestions. Each post is its own conversation, and
  `payload.thread` holds its title and opening message. Unlike chat, a new post asks whoever runs
  the place to look at it, so a new bug report or suggestion is an item at about 0.4 (0.8 when
  starred), titled by what it reports: "Look at kit's report: saved streaks not showing up". Further
  replies in a post attach to its item. A post the user started or replied in arrives as
  `thread_reply` instead. A post arrives once the user has opened it in Discord, so they have seen
  it; when a later observation shows they replied, rescore its item down.
