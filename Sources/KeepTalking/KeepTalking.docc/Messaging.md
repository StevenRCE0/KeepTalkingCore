# Messaging and Contexts

Create or join a conversation context, exchange messages inside it, page through its history, and give its participants human-readable names.

## Overview

A *context* is KeepTalking's unit of membership, history, and encryption. It is a
container identified by a UUID: messages, attachments, threads, and side notes all
hang off it, and every node that holds the context's group secret can read what is
published into it. A *node* — ``KeepTalkingNode`` — is one participating device
identity. The pairing of the two is deliberately simple: nodes are who, contexts are
where.

``KeepTalkingClient`` is always scoped to exactly one context, fixed at construction
through ``KeepTalkingConfig``. That is why "switching contexts" means building a new
configuration with ``KeepTalkingConfig/withContextID(_:)`` and constructing a second
client rather than reconfiguring the first — the room the client attaches to on the
transport is derived from the context. Hosts that present several conversations at
once keep a pool of clients keyed by context, all attached to one process-wide
transport. See <doc:GettingStarted> for the full setup path.

``KeepTalkingContext`` itself carries very little state: an ID, a last-activity
`updatedAt`, and the list of mark messages this node has already consumed.
Everything interesting is in its children. Note that sync metadata is *not* stored
on the row — it is derived from the context's message rows on demand when a sync
stream is built, so there is nothing to keep up to date.

`updatedAt` is a plain field rather than an auto-updating timestamp, because it is
advanced *forward-only* by writes to those children — an incoming batch of old
messages must never drag a context's last-activity time backwards. Single-model
writes (sending a message, updating a continuation state, saving an attachment)
advance it through a model middleware whose update is conditioned on the child being
newer. The sync path saves its page one row at a time inside a single transaction, so
those writes advance it through the same middleware.

### Creating a context

`KeepTalkingContextActuator.createContext(contextID:named:)` inserts the context row
and, when given a name, its alias. It is a database operation, so it runs before any
client exists — a daemon backend materialising a context on request, or a view model
preparing a conversation before anyone connects — and inside a client scope through
`kt.database`. Use it when this node originates the conversation.

```swift
let context = try await KeepTalkingContextActuator.createContext(
    contextID: contextID, named: "Design review"
)(store.database)
```

It does not mint a secret, because secrets are client-and-keychain concerns:
`KeepTalkingNodesActuator.ensureGroupChatSecret(for:)` mints one, and
``KeepTalkingClient/connect()`` does so for the client's own context. It inserts
exactly one row: creating a context that already exists throws
`KeepTalkingClientError.contextAlreadyExists` rather than silently adopting it.

A name is optional. It is trimmed of surrounding whitespace, and an
empty result simply means no alias is recorded — the context is still perfectly
usable, it just displays by identifier.

### Joining a context

Joining is the mirror image of creating. You already know the context UUID, and what
you need is its group secret, which reaches you out of band or through the trust
invitation handshake. Register the context row with
`KeepTalkingContextActuator.createContext(contextID:named:)` — once, like any other
context — then build a configuration for it, construct a client, install the shared
secret with `KeepTalkingNodesActuator.setGroupChatSecret(_:for:)`, and connect.

```swift
try await KeepTalkingContextActuator.createContext(contextID: joinedContextID)(store.database)
let config = existingConfig.withContextID(joinedContextID)
let client = KeepTalkingClient(config: config, identity: identity, transport: transport)
try await KeepTalkingNodesActuator.setGroupChatSecret(sharedSecret, for: joinedContextID)(client)
try await client.connect()
```

Nothing on the joining side creates the row for you: `KeepTalkingNodesActuator.setGroupChatSecret(_:for:)`
and ``KeepTalkingClient/connect()`` both throw `missingContext` for a context this
node has not registered, so a secret is never stored for a context that does not
exist. Do *not* reach for `KeepTalkingNodesActuator.ensureGroupChatSecret(for:)` (or
connect) before installing the shared secret: it would mint a brand-new secret that no
peer holds, and the resulting client would be unable
to read or write the conversation it thinks it joined.

### Group chat secrets and what they gate

Each context has one 256-bit symmetric key, stored in the keychain under
``KeepTalkingKeychainKey/groupSecret(contextID:)`` — never in the model database.
`KeepTalkingNodesActuator.ensureGroupChatSecret(for:)` returns the stored secret or mints
one if none exists, and `KeepTalkingNodesActuator.setGroupChatSecret(_:for:)` replaces it
with a secret you obtained elsewhere. Both require the context row to exist before
they write a secret, throwing `missingContext` otherwise; `setGroupChatSecret` rejects
empty data rather than storing an unusable key.

The secret is what makes a context private, and it gates more than chat text:

- **Transport payloads.** The secret addresses the context's room on the transport
  and derives the key that seals every envelope and blob chunk in it, so only nodes
  holding the secret can read the traffic or even tell which context it belongs to.
  ``KeepTalkingClient/connect()`` ensures a secret exists before attaching; a node
  holding a different secret is in a different room and sees nothing that opens.
- **Peer invites.** `KeepTalkingNodesActuator.sendPeerInvite(_:claimingSlot:)` carries a
  single-use invite to one member inside the context's sealed room; the key exchange
  itself then runs directly between the two devices.
- **Voice sessions.** A call's audio key is derived from the context secret and the
  call's session ID, so realtime audio is protected by the same secret as chat.
- **Push wake previews.** Wake notification payloads are decrypted with the
  context secret to render a preview; without it the preview cannot be recovered.

Because of this, sending is defensive: the send path calls
`KeepTalkingNodesActuator.ensureGroupChatSecret(for:)` for the target context before it
attempts any transport push. Note the asymmetry that follows — minting a secret is
safe for a context you originate, and useless for a context someone else already
shares. For those, install theirs.

### Sending messages

`KeepTalkingMessagingActuator.send(_:in:sender:type:agentTurnID:emitLocalEnvelope:)` persists
a message and broadcasts it. Only the text and the target are required; the target
may be a ``KeepTalkingContext`` or a bare context UUID, and overloads accept local
files (`attachments:`) or blobs already present in the blob store
(`existingBlobs:`).

```swift
try await KeepTalkingMessagingActuator.send("Shipping the branch now.", in: context)(client)
```

One check runs before anything is written. Content larger than
``KeepTalkingMessageLimits/maximumContentBytes`` — 512 KiB, half the envelope
ceiling, to leave room for sealing and framing overhead — throws
`KeepTalkingClientError.messageTooLarge` and no row is created. Transport does not
fragment envelopes, so a message past that ceiling could be neither pushed nor
replicated; refusing it at creation is what stops it from becoming a permanently
retrying outbox row that also stalls the sync page containing it.

Past that guard the ordering is the important part, and it is local-first. The
client resolves the current node, requires the context row, defaults the sender to this
node when none is given, saves the message with a time-ordered UUIDv7 primary key,
persists any attachments, and — if `emitLocalEnvelope` is true — fires the local
envelope sink so the UI can render the message immediately instead of waiting for it
to come back off the wire. Saving the message is also what advances the context's
`updatedAt`, through the touch middleware rather than an explicit step.

Only then does transport enter the picture, and from that point failures no longer
throw. The message is already durable, so it is enqueued on the outbox, pushed, and
cleared from the outbox on success. A transport failure is logged and simply leaves
the row in place: the outbox records nothing about the attempt — no error, no retry
count — because it is purely a delivery hint that the next drain retries when the
room can take sends again. Even if it never drains, the message still reaches peers through
ordinary context sync. A caller that gets no error back has a persisted message, not
necessarily a delivered one.

Two smaller behaviours are worth knowing. Wake notifications are only considered for
plain `.message` rows, and the preview text is truncated to 160 characters. And on
the receiving side, a message from a node this device has never seen creates that
``KeepTalkingNode`` row plus a ``KeepTalkingNodeRelation`` in the `.pending` state —
receiving a message from a stranger records the stranger, it does not trust them.

There is no bulk "send the whole context" call. Replicating history in bulk is the
context sync path's job, not the send path's: a joining or reconnecting node pulls
the messages it is missing through sync rather than having a peer push a
whole-context envelope at it.

### Reading history

History is read by key. A ``KeepTalkingMessageKey`` is a row's `(timestamp, id)`
position exactly as the store holds it, and a ``KeepTalkingMessageRange`` is the rows
between two cuts — everything, or one thread's — so every page, count and offset is
exact and runs off the `(context, timestamp, id)` index. Nothing reads a context
whole.

```swift
let page = try await withDatabase(
    store.database,
    lane: .interactive,
    KeepTalkingMessagingActuator.messagePage(in: contextID, direction: .backward, limit: 50)
)
```

A page is taken from the newest edge of the range for `.backward` or its oldest for
`.forward`, and comes back oldest first with the keys the store holds for its rows
(``KeepTalkingMessagePage/keysByID``) and, when asked, the attachments and blob
records that ride along. To page on, cut the range at the page's edge:

```swift
var range = KeepTalkingMessageRange.all
let page = try await KeepTalkingMessagingActuator.messagePage(
    in: contextID, range: range, direction: .backward, limit: 50
)(database)
if page.hasMore, let first = page.firstKey {
    range = range.before(first)                // the next older page
}
```

A chat list docked at the bottom starts from `.all` and walks `.backward`; a thread
view starts from `KeepTalkingMessagingActuator.threadRange(_:)` and walks `.forward`. Rows
that change reach an open window by id through
`KeepTalkingMessagingActuator.messages(withIDs:in:attachments:)`; counts, offsets and thread
geometry come from `KeepTalkingMessagingActuator.messageCount(in:range:)`,
`KeepTalkingMessagingActuator.messageKey(atOffset:in:range:)` and
`KeepTalkingMessagingActuator.threadLayout(in:)`.


### Message types

Every row is a ``KeepTalkingContextMessage``, and its
``KeepTalkingContextMessage/MessageType`` says what kind of thing it is. The
distinction matters beyond rendering: the agent transcript builder replays only
`.message` rows, so everything else is chat-surface or bookkeeping rather than
working context.

- `.message` — ordinary conversation text. The only type included in agent context
  replay, and the only type that triggers a wake notification.
- `.thinking` — reasoning emitted by the model on a turn. Stored beside the
  assistant message so the UI can show it, excluded from agent-to-agent replay.
- `.intermediate` — an in-flight tool-invocation hint carrying a human-readable
  label, plus — for non-built-in tools — the target node, action ID, and action
  name. The arguments the agent passed ride along too, but *sealed pairwise* to the
  caller and the executor. The row itself replicates to every member of the
  context, so the hint stays legible to everyone while the arguments open only for
  those two ends; `openSealedCallParameters` returns `nil` for anyone else.
- `.markTurningPoint` and `.markChitterChatter` — annotations that signal a
  topic shift (naming the thread it closes and the one it opens) or flag a message
  as noise. They are ordinary messages, so they replicate through normal sync.
  Turning points are the whole of a context's threading: the agent marks them, and
  a person does too through `KeepTalkingMessagingActuator.markTurningPoint(at:previousTopicName:currentTopicName:in:)`,
  `KeepTalkingMessagingActuator.removeTurningPoint(at:in:)` and
  `KeepTalkingMessagingActuator.moveTurningPoint(from:to:in:)`. After storing or deleting one,
  and after every completed sync, a node re-derives its threads from the turning
  points it holds, so its thread rows always partition the context with exactly
  one live thread. Chitter-chatter marks are applied once and recorded in the
  context's consumed-marks list, which is not itself propagated.
- `.agentTurnContinuation` — a suspended agent turn waiting on a remote user, with
  its tool call ID, the action and target node, a continuation kind, an
  asymmetrically encrypted payload, and an
  ``KeepTalkingContextMessage/AgentTurnContinuationState``. These rows sync by
  *replacement*: when a non-pending state arrives for a continuation that already
  exists locally, it is updated in place and re-emitted rather than dropped as a
  duplicate.
- `.transcript` — speech text, tagged with a
  ``KeepTalkingContextMessage/TranscriptSource`` distinguishing on-device
  recognition from a realtime voice API.
- `.haywire` — a visible marker that an agent run ended abnormally, carrying a
  ``KeepTalkingContextMessage/HaywireReason`` of `failed` or `cancelled`.
- `.voiceCallSeal` — one durable, syncable entry per voice call, pointing at the
  session whose full transcript is stored separately. Its message ID is derived
  from the session ID so concurrent sealers on different nodes converge on a
  single entry.

### Senders

``KeepTalkingContextMessage/Sender`` has two shapes. `.node(node:)` attributes a
message to a peer device by UUID and is the default when you send without an
explicit sender. `.autonomous(name:node:model:)` attributes it to an AI agent: the
name is the role label, the node identifies which device ran the agent, and the
model records which model produced it. ``KeepTalkingContextMessage/Sender/nodeID``
extracts the UUID from the node case and returns `nil` for autonomous senders,
which is exactly the check that keeps agent output from being mistaken for a peer.

The distinction runs deep enough that the sender relation logic ignores autonomous
senders entirely — an agent is not a stranger to record and trust; the node that
ran it already is.

### Agent turn IDs

``KeepTalkingContextMessage`` carries an optional `agentTurnID`. One UUID is minted
per agent run and stamped on every row that run produces: the user's prompt message,
the assistant's replies, its thinking rows, its intermediate hints, and any
continuation it suspends on.

That single identifier does three jobs. It lets the UI recognise a prompt as an AI
prompt and style it accordingly, with no in-band `@AI` text marker polluting the
message body. It groups a run's output for display. And it scopes cleanup and
resumption: when a run finishes or is cancelled, continuations still pending for
that turn ID are cancelled, and a continuation response coming back from a remote
node is matched to the suspended turn through it. Messages typed by a human outside
an agent run simply leave it `nil`.

### Naming things: aliases and tags

Contexts, nodes, threads, and actions are all identified by UUIDs, which are
excellent keys and terrible labels. ``KeepTalkingMapping`` is the single abstraction
that attaches human meaning to any of them. A mapping row names its subject through
``KeepTalkingMappingTarget`` — `.node`, `.context`, `.thread`, or `.action`, with
exactly one of the four foreign keys populated and the other three explicitly null —
and carries a ``KeepTalkingMappingKind`` of either `alias` or `tag`.

Both kinds store the trimmed value the user typed alongside a lowercased normalized
value used for lookup and deduplication, so `"Design Review"` and `"design review"`
are the same tag but only the first spelling is displayed. Removal is always a soft
delete: rows are stamped with a deletion date and filtered out of reads by default,
which is what allows re-adding a tag to revive its original identity and colour.

**Aliases** are the single display name for a target. There is at most one live
alias per target, and `setAlias` enforces that invariant: it upserts the primary row
and soft-deletes any extras it finds. Passing `nil` — or a string that trims to
empty — soft-deletes the alias entirely, returning the target to displaying by
identifier.

Aliases can additionally be **scoped to a context**. A mapping row's
`scopeContext` is orthogonal to its target: a `.node`-target alias with a scope
names that node *within* one context only ("Reviewer" in the paper workspace),
leaving its global name untouched everywhere else. Every alias operation takes
an optional `scopeContextID` — `nil` (the default) addresses only global rows,
a context id only that context's rows, so global and scoped aliases never
collide in upserts or soft-deletes, and the one-live-alias invariant holds per
`(target, scope)` pair. Resolution is scoped-first with global fallback (see
below). Scoped rows are cascade-deleted with their context. Tags currently
ignore scope and stay global.

**Tags** are many-per-target labels, optionally grouped by a namespace. A tag is
unique per target within a `(namespace, normalized value)` pair, so adding the same
tag twice is idempotent and adding one that was previously removed revives it. Tag
colours are chosen for consistency rather than per-row novelty: a new tag inherits
the colour of the oldest existing tag row anywhere with the same namespace and
value, and only falls back to a generated pastel hex when the tag is genuinely new.
An empty or whitespace-only namespace normalizes to none, so there is exactly one
unnamespaced bucket rather than several indistinguishable ones.

```swift
try await KeepTalkingNodesActuator.setAlias("Design review", for: .context(contextID))(database)
try await KeepTalkingNodesActuator.addTag("urgent", namespace: "priority", to: .context(contextID))(database)

let urgent = try await KeepTalkingNodesActuator.tags(for: .context(contextID), namespace: "priority")(database)
```

### Operations and their scope

Every operation on an actuator is a closure over the scope it needs, and nothing runs
until it is applied to one. Operations that only read or write rows, like every mapping
operation, take a database; operations that send, sign or reach a peer take a context that
has what they need, up to a whole client:

```swift
// A host that only owns the store:
try await KeepTalkingNodesActuator.addTag("archived", to: .thread(threadID))(store.database)

// With a live client:
try await KeepTalkingMessagingActuator.send("Archived it.", in: contextID)(client)
```

Naming is not a connected-client concern, so a daemon answering "list contexts", a
view model rendering a picker across every context, or a process that has not
connected its transport applies the mapping operations to its database directly. A
client scope runs database operations too, through `kt.database`. Applying an
operation to the wrong kind of scope does not compile.

To run several operations, or to put them on a database lane, open a scope:
``withKeepTalkingClient(_:lane:_:)-(_,_,KeepTalkingClientActuator<T>)`` hands its body the client's context, and
``withDatabase(_:lane:_:)-(_,_,KeepTalkingDatabaseActuator<T>)`` its database. Either also takes a single operation in
place of the body.

### Rendering names efficiently

Resolving names one query at a time does not scale to a message list. ``KeepTalkingAliasLookup``
is the answer: build it once from a mapping snapshot with
`KeepTalkingNodesActuator.aliasLookup()` (or the pure
``KeepTalkingNodesActuator/aliasLookup(mappings:)`` over mappings you already loaded), then
resolve synchronously as you render.

```swift
let lookup = try await KeepTalkingNodesActuator.aliasLookup()(store.database)
for message in page {
    let who = lookup.resolve(sender: message.sender)
    print(who.combined())   // "Ada (Bright Otter)", or just "Bright Otter"
}
```

``KeepTalkingAliasLookup/resolve(sender:fallback:)`` understands both sender shapes:
node senders resolve through their alias, and autonomous senders render as the role
name joined to the name of the node that ran the agent. The resulting
``KeepTalkingAliasResolution`` separates the display name from the identifier, so a
UI can show a primary label, an optional secondary identifier, or a combined string,
and can tell from ``KeepTalkingAliasResolution/isFallback`` whether it is showing a
real alias or a stand-in.

The lookup buckets context-scoped aliases separately, so one snapshot serves
every scope. Renderers pinned to a single context call
``KeepTalkingAliasLookup/scoped(to:)`` once at construction — the returned view
overlays that context's aliases on the global map, and every downstream
`alias`/`resolve` call is scope-correct without threading a context id through
each signature. Code serving several contexts from one cached lookup uses the
bucketed accessors (`alias(for:in:)`, `resolve(_:in:fallback:)`,
`resolve(sender:in:fallback:)`) instead; both forms fall back to the global
alias when the scope has none.

## Topics

### Contexts

- ``KeepTalkingContext``
- ``KeepTalkingOperatorContext``
- ``KeepTalkingContextActuator``

### Group chat secrets

- ``KeepTalkingNodesActuator``
- ``KeepTalkingKeychainKey/groupSecret(contextID:)``

### Sending messages

- ``KeepTalkingMessagingActuator``
- ``KeepTalkingLocalAttachmentInput``
- ``KeepTalkingExistingBlobReference``
- ``KeepTalkingMessageLimits``

### Reading history

- ``KeepTalkingMessagingActuator``
- ``KeepTalkingMessageKey``
- ``KeepTalkingMessageRange``
- ``KeepTalkingMessagePage``
- ``KeepTalkingMessagePageDirection``

### Message shape

- ``KeepTalkingContextMessage``
- ``KeepTalkingContextMessage/MessageType``
- ``KeepTalkingContextMessage/Sender``
- ``KeepTalkingContextMessage/TranscriptSource``
- ``KeepTalkingContextMessage/HaywireReason``
- ``KeepTalkingContextMessage/AgentTurnContinuationState``

### Participants

- ``KeepTalkingNode``
- ``KeepTalkingNodeRelation``
- ``KeepTalkingRelationship``

### Aliases and tags

- ``KeepTalkingMapping``
- ``KeepTalkingMappingTarget``
- ``KeepTalkingMappingKind``
- ``KeepTalkingMappingError``
- ``KeepTalkingNodesActuator``

### Displaying names

- ``KeepTalkingAliasLookup``
- ``KeepTalkingNodesActuator``
- ``KeepTalkingNodesActuator/aliasLookup(mappings:)``
- ``KeepTalkingAliasLookup/resolve(sender:fallback:)``
- ``KeepTalkingAliasResolution``
- ``KeepTalkingAliasResolution/IDDisplayMode``
