Each Signal observation is the new messages in one chat since the last poll, from chats the user
chose. payload.messages are the latest few, oldest first; "you" is the user.

- Kinds: `direct` is a 1:1 chat, `group` a group chat, `mention` a group chat where someone
  @-mentioned the user or replied to them, `note_to_self` the user's Note to Self chat.
- `payload.priority` means the user starred this chat as one that matters most to them, such as
  their partner's. There, a request, a question to the user, a plan with a time or something the
  user promised is always an item, with importance 0.8 or more. Ordinary chat still isn't.
- Make an item only for something the user needs to do or answer: a question or request to them,
  something they promised ("I'll send it tonight"), something they said they need to do, even in
  passing ("I need to wash the dog"), or a plan with a time. Chit-chat, reactions, links shared for
  interest and plans already settled are not items.
- `lastFromYou` means the user sent the latest message, so the next move is usually the other
  person's. Make an item only if the user promised something or said they need to do something.
  Read every message in payload.messages, not only the latest.
- In groups, messages not addressed to the user rarely need an item unless they are mentions.
- Note to Self messages are usually reminders the user wrote down: make an item for each distinct
  thing to do, titled close to how they wrote it. Links or reference notes on their own are not
  items.
- Titles name the person and the thing: "Reply to Sam about Saturday's dinner". Never just
  "Reply to Sam on Signal": if the topic isn't clear, quote the question, e.g.
  'Answer Sam: "did you book it?"'.
- `[code]`, `[code block]`, `[spoiler]` and `[attachment]` mark content left out on purpose. Never
  guess what it was.
- Attach new messages to the open item for the same chat and topic instead of making a new one.
