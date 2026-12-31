# Events and Observation

How a host application learns that something changed: the signals of the SDK, what each kind is for, and the contract they are delivered under.

## Overview

A host does not poll. Everything the SDK knows is behind a **signal** that the host reads,
observes or iterates. Which kind of signal carries a fact depends on where the fact lives:

| The fact | Kind | A reader gets |
|---|---|---|
| Just happened | ``KeepTalkingSignal`` | Each value once |
| Is held in memory | ``KeepTalkingStateSignal`` | The current value |
| Is held in memory, one entry per key | ``KeepTalkingBatchSignal`` | The current entries, and what changed |
| Is stored in the database | ``KeepTalkingStored`` around either of the two above | The same, kept up to date from the database |

Nothing announces a stored change by hand. Code writes to the database and says nothing;
the stored signals notice the write and read what it touched.

Handlers that *return a decision* — ``KeepTalkingClient/setActionCreationHandler(_:)``,
the MCP and ACP auth handlers, ``KeepTalkingClient/setSemanticSearchCallback(_:)`` — are
request and response, not events, and remain closures.

## The kinds of signal

### Events

``KeepTalkingSignal`` delivers each value sent after you subscribed and replays nothing.
Use it for things that happen: an invite arrived, a turn finished, a line was logged.

### State

``KeepTalkingStateSignal`` holds one value. ``KeepTalkingStateSignal/current`` reads it
at any time, and subscribing replays it first, so a late subscriber never starts from an
unknown state. Sending the value it already has does nothing: no delivery, no wake-up.

It is `Observable`. A SwiftUI body that reads `current` renders again when it changes,
with no subscription and no copy in a view model.

### Batches

A ``KeepTalkingBatchSignal`` is state signals by key, changed together. It conforms to
``KeepTalkingDifferential``, the protocol for signals made of atomic ones:

- `signal[key]` reads one entry. The reader is woken by that entry alone.
- ``KeepTalkingDifferential/signal(for:)`` is that entry's own state signal: its value,
  and `nil` while there is none.
- ``KeepTalkingDifferential/keys`` is the order. ``KeepTalkingDifferential/current`` is
  every value in that order; a reader of either is woken when it changes.
- A subscriber gets **batches**: `[Key: Value?]`. The first holds every entry. Each later
  one holds only the entries that changed together, with `nil` for one that went away.
  Applying the batches in order gives the current entries.

Differential is opt-in. A dictionary that is always read whole stays a plain state
signal; a batch signal is for state whose readers each want one entry.

```swift
// Who is online, per conversation.
let statuses = identity.conversationStatuses

statuses[contextID]?.onlineNodeIDs          // this conversation's row reads its own entry
statuses.observe { batch in                 // [UUID: KeepTalkingConversationStatus?]
    for (contextID, status) in batch { … }  // only the conversations that changed
}
```

### Stored signals

``KeepTalkingStored`` keeps a state or batch signal up to date from the database. It first
reads when first used. After that it follows every committed write to the tables it
watches: it waits a moment for a burst to end, reads only the rows those writes touched,
and sends them as one batch. A transaction counts once, when it commits.

``KeepTalkingIdentity/stored`` has them:

```swift
let stored = identity.stored

stored.contexts[contextID]?.updatedAt    // one row; woken when that row is written
stored.contexts.current                  // every row; woken by any batch
stored.threadBoundaries[contextID]       // read for a conversation the first time it is asked for
```

Code that has just written and must see its own write waits for it:

```swift
try await thread.save(on: identity.database)
try await stored.threads.caughtUp()      // returns once the write is in the signal
```

``KeepTalkingStored/caughtUp(lane:)`` reads nothing when nothing was written, so it is
safe to call freely. ``KeepTalkingStored/isLoaded`` says whether the first read has been
published, and ``KeepTalkingStored/value(for:lane:)`` returns one entry once it has been
read.

A table that a deletion cascades into is read whole.

### Writes from elsewhere

Every write reaches the signals through one place, ``KeepTalkingRowLog/register(_:)``. Fluent
writes to a store are registered for you. Two other kinds need a word:

- **Another process, or a second store on the same file.** Say who a store is when opening
  it: the running app's is the ``KeepTalkingStoreRole/owner``, and one opened for a moment by
  an extension or a clean-up is a ``KeepTalkingStoreRole/guest``. A guest leaves the owner a
  note of the rows it wrote. The owner takes it in at once, or on its next read if it was
  suspended.
- **Raw SQL.** Register the rows once the write is committed:

```swift
store.rowLog.register(.rows([messageID], of: KeepTalkingContextMessage.self))
```

### Message windows

A conversation's messages are a stored signal with a parameter: what to show.
``KeepTalkingStoredSignals/messages(in:scope:pageSize:maxLoaded:)`` makes a
``KeepTalkingMessageWindow``, and ``KeepTalkingMessageWindow/show(_:)`` sets its focus: the
latest rows, the oldest, or a page on either side of one row. The range follows the focus.

```swift
let window = identity.stored.messages(in: contextID)
try await window.show(.latest)           // the range moves onto the newest page

window.messages.current                  // the rows inside the range, in order
window.messages[messageID]               // one row
window.position.current.hasOlder         // whether the conversation has rows before the range

try await window.show(.around(rowID))    // reads only the rows that are missing around this one
```

One request is one batch: the rows that came in and the ones dropped from the far end.
Rows already here are kept when the new range touches them, and replaced when it doesn't.
``KeepTalkingMessageWindow/position`` changes after the rows do, so its `focus` says which
request they answer. A view asks for the rows around where the reader is, and needs to ask
again only once that answer is here.

A write to a message, to one of its attachments or to their files reaches the rows
inside the range. A row outside it is ignored. ``KeepTalkingMessageWindow/blobRecords`` has
the files of the attachments in the window, and `scope` limits a window to one thread.

## The delivery contract

Every signal delivers **asynchronously, in the order sent, one handler at a time, on the
signal's own task** — never inline on the code that produced the value. Nothing hops to
the main actor for you.

Each signal is one unbounded `AsyncStream` drained by one task; `send` is a synchronous,
non-blocking yield. Three consequences follow:

- A producer may send while holding its own locks, and no handler can re-enter it.
- Order is total within one signal. A state signal's replay is ordered against
  concurrent sends, so `current` never disagrees with the last value a subscriber saw.
- A slow handler delays the values behind it for every subscriber of that signal.
  Handlers are synchronous; a host that drives UI hops off instead —
  ``KeepTalkingObservable/observeOnMain(lane:_:)`` does the `Task { @MainActor in … }`
  for you and lets the handler await, at the cost that a suspended handler can be
  overtaken by the next value's hop.

Order across signals is undefined: each has its own task. Write handlers as idempotent
reactions, not as steps that depend on another signal having fired first.

Observation is different from delivery. A reader of `current`, or of one entry, is told
that it changed, after the change, on whatever thread made it. It reads the new value
when it next runs. Observation coalesces and never replays history: right for state,
wrong for events, so event signals are not `Observable`.

A subscription lives as long as the signal unless you call
``KeepTalkingSignalSubscription/cancel()``. A ``KeepTalkingObservable/values`` stream
ends when its task is cancelled or the signal's owner is released.

Each inbound envelope is handled in its own task inside the SDK, so **delivery order
between two different envelopes is not guaranteed**. The SDK holds an attachment that
outruns its message until the message lands.

## Using signals

### Reading

**In a view, read the signal.** There is nothing to subscribe to or copy:

```swift
struct ConversationRow: View {
    let identity: KeepTalkingIdentity
    let contextID: UUID

    var body: some View {
        let online = identity.conversationStatuses[contextID]?.onlineNodeIDs.count ?? 0
        Label(title(of: identity.stored.contexts[contextID]), systemImage: online > 1 ? "person.2" : "person")
    }
}
```

This row renders again when its conversation's status or row changes, and for no other
conversation's.

**To react, observe.** `observeOnMain` for work that touches UI state, `observe` for
work that must stay off the main actor. A handler on `observe` runs on the signal's task;
keep it short and spawn a task for anything that awaits:

```swift
client.peerInvites.observeOnMain { received in
    await model.handle(received.invite, in: received.contextID)
}
client.log.observe { line in logger.debug("\(line)") }      // thousands a second on a reconnect
```

**To wait for a condition, iterate.** A state signal replays `current` as the first
element, and the loop ends on cancellation or when the owner is released:

```swift
for await state in peer.signals.lifecycle.values where state.state == .running { break }
```

A host that swaps clients must guard against a late delivery from a client it has let
go. Keep the ``KeepTalkingSignalSubscription`` and cancel it, or check in the handler.

### Where the signals are

- ``KeepTalkingClientSignals``, as ``KeepTalkingClient/signals``, has what happens in one
  conversation. The client is `@dynamicMemberLookup` over it, so `client.envelopes` and
  `client.signals.envelopes` are the same handle.
- ``KeepTalkingFollowedConversations/signals`` has the same for conversations without a
  client. Bind it once with the handlers you bind to clients.
- ``KeepTalkingIdentity`` has what belongs to the node whichever conversation is open:
  ``KeepTalkingIdentity/stored``, ``KeepTalkingIdentity/conversationStatuses``,
  ``KeepTalkingIdentity/queues``, ``KeepTalkingIdentity/actionRuns``,
  ``KeepTalkingIdentity/voiceCallPresence`` and ``KeepTalkingIdentity/grantCommits``.
- ``KeepTalkingPeerSignals``, as ``KeepTalkingPeerClient/signals``, has the user's other
  devices and direct connections.

### Sending — inside the SDK

Sending is internal to the package; a host never sends. An operation reaches its signals
through its scope:

```swift
kt.signals.actionCallActivities.send(.init(requestID: id, contextID: contextID, …, phase: .began))
```

State is changed in place, and the signal works out whether anything changed:

```swift
statuses.mutate { $0[contextID]?.onlineNodeIDs = presence.online }   // a batch signal: one entry
state.mutate { $0.isAttached = true }                                // a state signal
```

Stored data has no send at all:

```swift
try await note.save(on: kt.database)     // identity.stored.sideNotes follows
```

### Adding a signal

Choose the kind by where the fact lives.

- **It happens.** Add a ``KeepTalkingSignal`` to ``KeepTalkingClientSignals``. Nothing
  else to wire: the client forwards any key path on the box.
- **It is held in memory.** Add a ``KeepTalkingStateSignal``, or a
  ``KeepTalkingBatchSignal`` when readers want one entry each. The identity or the box
  owns it; the component that changes it is given the handle.
- **It is stored.** Add it to ``KeepTalkingStoredSignals``. A table is one line. A value
  per conversation says which tables it watches, which keys a write touches and how to
  read one.

Never add a signal that says a stored row changed, a counter that exists to make a view
render again, or a copy of a signal's value in the host.

A real member of ``KeepTalkingClient`` shadows a forwarded one, so never add a client
*method* whose base name matches a signal. Link signals in documentation as
``KeepTalkingClientSignals/envelopes``-style paths: the forwarded names are not symbols.

### Testing

Events deliver asynchronously, so a test records and waits for a count. The package's
`SignalRecorder` is the pattern:

```swift
let invites = SignalRecorder<KeepTalkingPeerInviteReceived>()
client.peerInvites.observe(invites.record)
…
await invites.waitForCount(1)
await invites.settle()                   // "nothing more" needs the signal's task to drain
#expect(invites.snapshot.count == 1)
```

State changes synchronously, so a test reads it straight after the call. A stored signal
is read after `caughtUp()`:

```swift
try await context.save(on: store.database)
try await stored.contexts.caughtUp()
#expect(stored.contexts[context.id] != nil)
```

`withObservationTracking` checks who is woken:

```swift
withObservationTracking { _ = stored.contexts[watched] } onChange: { woken.record(true) }
try await other.save(on: store.database)
try await stored.contexts.caughtUp()
#expect(woken.snapshot.isEmpty)
```

## Conversations

Whether a client is active is ``KeepTalkingClient/isActive``. How a conversation's room is
doing and who is online in it are in ``KeepTalkingIdentity/conversationStatuses``, a batch
signal with an entry for every followed conversation, open or not;
``KeepTalkingFollowedConversations/statuses`` is the same signal.
``KeepTalkingFollowedConversations/arrivals`` reports each member who comes online. There
is no transport to restart from here: recovery belongs to the process-wide transport. See
<doc:Transport>.

``KeepTalkingClientSignals/executorRegistration`` is a state signal of
``KeepTalkingExecutorRegistration`` reporting
`KeepTalkingOrchestrationActuator.registerLocalActionsInExecutors()`:
`registering(source:name:completed:total:)` before each granted local action,
`finalizing` while the tool catalog is rebuilt, then `idle`.

## Messages

What a conversation holds is in its ``KeepTalkingMessageWindow``. The events beside it:

- ``KeepTalkingClientSignals/envelopes`` — one `any KeepTalkingEnvelope` per thing that
  arrived or was sent: after the SDK's own handlers ran, and only when the envelope
  changed something here; the echo of an outgoing message and each of its attachments;
  and a continuation message whose state moved. Use it for what a message *causes* —
  a notification, a sound — and not to refresh what is shown.
- ``KeepTalkingClientSignals/messageDeletions`` — which messages a deletion took away
  and which it kept, for clearing notifications and showing what was removed.
- ``KeepTalkingClientSignals/contextSyncEvents`` — ``KeepTalkingContextSyncEvent`` values
  (`started`, `messagesApplied`, `completed`, `failed`) correlated by `syncID`, for
  showing that a sync is under way.
- ``KeepTalkingClientSignals/blobAvailabilityChanges`` — a file became ready or went
  missing. A window's ``KeepTalkingMessageWindow/blobRecords`` already follows the files
  it shows; this is for pictures outside a chat.

## Stored data

``KeepTalkingStoredSignals`` has a table signal for nodes, contexts, threads, mappings,
actions, grants, peer intents and side notes, and
``KeepTalkingStoredSignals/threadBoundaries`` for each conversation's thread boundaries,
read for the conversations that are asked for.

``KeepTalkingQueues``, on ``KeepTalkingIdentity/queues``, has the AI queue as a stored
state signal: a ``KeepTalkingAgentRunSnapshot`` per prompt, following its table.
``KeepTalkingQueues/turnCompletions`` is the event for a turn that finished.

``KeepTalkingClientSignals/semanticIndexReconciliations`` is a request, not a change: it
asks the host to bring its semantic index for a conversation up to date. The stored
thread rows remain the source of truth.

## Action calls and grants

The action calls in use never reach the database. ``KeepTalkingActionRunPool`` on
``KeepTalkingIdentity/actionRuns`` holds a ``KeepTalkingActionRun`` per call this device
runs or waits for, until ``KeepTalkingActionRunPool/keepsEnded`` after it ends.
``KeepTalkingPeerSignals/ownedDeviceActionRuns`` has the same for the user's other devices.

- ``KeepTalkingClientSignals/actionCallActivities`` — ``KeepTalkingActionCallActivity``
  `began` and `ended(outcome)` pairs around every action call this node makes or serves.
- ``KeepTalkingIdentity/grantCommits`` — one `[KeepTalkingGrantCommit]` per committed
  grant mutation, one commit per peer whose access changed. Never sent when the mutation
  throws.
- ``KeepTalkingClientSignals/peerInvites`` — a member of this context invited this node
  to connect directly; accept it with ``KeepTalkingPeerClient/acceptInvite(_:in:)``. The
  same call takes an invite that came by link or QR code.
- ``KeepTalkingPeerSignals/invites`` — the invites this node has open, the people waiting
  for it to confirm them, and the invites it accepted and is still connecting.
- ``KeepTalkingPeerSignals/inviteFailures`` — an accepted invite failed for good.

## Voice

- ``KeepTalkingClientSignals/voiceTranscriptLines`` — every persisted transcript line, own
  microphone or a peer's.
- ``KeepTalkingIdentity/voiceCallPresence`` — who is in each conversation's call, as a
  batch signal with an entry per conversation.

## Diagnostics

``KeepTalkingClientSignals/log`` carries the diagnostic lines of the client's
conversation, from the transport threads to the agent loops — thousands a second during
a reconnect storm. It is an event signal, so subscribe before
``KeepTalkingFollowedConversations/activate(_:)`` or the early transport lines are lost.
The skill and MCP managers serve every conversation, so they write to the `onLog` given
to ``KeepTalkingIdentity`` instead.

## Topics

### Kinds of signal

- ``KeepTalkingSignal``
- ``KeepTalkingStateSignal``
- ``KeepTalkingBatchSignal``
- ``KeepTalkingDifferential``
- ``KeepTalkingStored``
- ``KeepTalkingObservable``
- ``KeepTalkingSignalSubscription``

### Where they are

- ``KeepTalkingClientSignals``
- ``KeepTalkingPeerSignals``
- ``KeepTalkingStoredSignals``

### Conversations

- ``KeepTalkingConversationStatus``
- ``KeepTalkingConversationArrival``
- ``KeepTalkingTransportStatus``
- ``KeepTalkingClientSignals/executorRegistration``
- ``KeepTalkingExecutorRegistration``

### Messages

- ``KeepTalkingMessageWindow``
- ``KeepTalkingMessageRange``
- ``KeepTalkingClientSignals/envelopes``
- ``KeepTalkingClientSignals/messageDeletions``
- ``KeepTalkingClientSignals/contextSyncEvents``
- ``KeepTalkingClientSignals/blobAvailabilityChanges``
- ``KeepTalkingBlobAvailabilityChange``

### Stored data

- ``KeepTalkingQueues``
- ``KeepTalkingAgentRunSnapshot``
- ``KeepTalkingAgentTurnCompletion``
- ``KeepTalkingThreadBoundary``
- ``KeepTalkingClientSignals/semanticIndexReconciliations``

### Action calls and grants

- ``KeepTalkingActionRunPool``
- ``KeepTalkingActionRun``
- ``KeepTalkingClientSignals/actionCallActivities``
- ``KeepTalkingIdentity/grantCommits``
- ``KeepTalkingClientSignals/peerInvites``
- ``KeepTalkingPeerInviteReceived``

### Voice

- ``KeepTalkingClientSignals/voiceTranscriptLines``
- ``KeepTalkingVoiceCallPresenceRegistry``

### Diagnostics

- ``KeepTalkingClientSignals/log``
