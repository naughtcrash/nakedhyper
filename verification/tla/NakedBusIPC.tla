--------------------------- MODULE NakedBusIPC ---------------------------
\* Traceability to SPARK/Ada Implementation:
\*   - BusSend     <-> NakedHyper_Bus.Bus_Send (called from Commit_Guest_Step_Exit)
\*   - BusRecv     <-> NakedHyper_Bus.Bus_Recv (called from Commit_Guest_Step_Exit)
\*   - RestartCell <-> NakedHyper_Bus.Bus_Notify_Cell_Restart (called from Begin_Cell_Restart)
EXTENDS Naturals, Sequences

CONSTANTS
    RingCap,
    MaxEpoch

\* Two channels across 3 cells:
\*   Ch 1 : Cell 1 -> Cell 2
\*   Ch 2 : Cell 2 -> Cell 3
Channels == {1, 2}
Producer(ch) == IF ch = 1 THEN 1 ELSE 2
Consumer(ch) == IF ch = 1 THEN 2 ELSE 3

VARIABLES
    chEpoch,       \* [Channels -> 1..MaxEpoch]
    ackEpoch,      \* [Channels -> 1..MaxEpoch]
    queue,         \* [Channels -> Seq([epoch: 1..MaxEpoch, payload: {10, 20}])]
    lastDelivered  \* [Channels -> [epoch: 0..MaxEpoch, resetSeen: BOOLEAN]]

vars == <<chEpoch, ackEpoch, queue, lastDelivered>>

Init ==
    /\ chEpoch       = [ch \in Channels |-> 1]
    /\ ackEpoch      = [ch \in Channels |-> 1]
    /\ queue         = [ch \in Channels |-> << >>]
    /\ lastDelivered = [ch \in Channels |-> [epoch |-> 0, resetSeen |-> TRUE]]

BusSend(ch, caller, msg) ==
    /\ caller = Producer(ch)
    /\ Len(queue[ch]) < RingCap
    /\ ackEpoch[ch] <= chEpoch[ch]
    /\ queue' = [queue EXCEPT ![ch] = Append(@, [epoch |-> chEpoch[ch], payload |-> msg])]
    /\ UNCHANGED <<chEpoch, ackEpoch, lastDelivered>>

BusRecv(ch, caller) ==
    /\ caller = Consumer(ch)
    /\ IF ackEpoch[ch] < chEpoch[ch] THEN
          /\ ackEpoch' = [ackEpoch EXCEPT ![ch] = chEpoch[ch]]
          /\ lastDelivered' = [lastDelivered EXCEPT ![ch] = [epoch |-> chEpoch[ch], resetSeen |-> TRUE]]
          /\ UNCHANGED <<chEpoch, queue>>
       ELSE
          /\ Len(queue[ch]) > 0
          /\ LET item == Head(queue[ch]) IN
             /\ queue' = [queue EXCEPT ![ch] = Tail(@)]
             /\ lastDelivered' = [lastDelivered EXCEPT ![ch] = [epoch |-> item.epoch, resetSeen |-> FALSE]]
             /\ UNCHANGED <<chEpoch, ackEpoch>>

RestartCell(cell) ==
    /\ \A ch \in Channels :
         (Producer(ch) = cell \/ Consumer(ch) = cell) => (chEpoch[ch] < MaxEpoch)
    /\ chEpoch' = [ch \in Channels |->
                    IF Producer(ch) = cell \/ Consumer(ch) = cell
                    THEN chEpoch[ch] + 1
                    ELSE chEpoch[ch]]
    /\ queue'   = [ch \in Channels |->
                    IF Producer(ch) = cell \/ Consumer(ch) = cell
                    THEN << >>
                    ELSE queue[ch]]
    /\ UNCHANGED <<ackEpoch, lastDelivered>>

Next ==
    \/ \E ch \in Channels, msg \in {10, 20} : BusSend(ch, Producer(ch), msg)
    \/ \E ch \in Channels : BusRecv(ch, Consumer(ch))
    \/ \E cell \in {1, 3} : RestartCell(cell)

TypeOK ==
    /\ chEpoch  \in [Channels -> 1..MaxEpoch]
    /\ ackEpoch \in [Channels -> 1..MaxEpoch]
    /\ \A ch \in Channels : Len(queue[ch]) <= RingCap

BoundedRingInvariant ==
    \A ch \in Channels :
        /\ Len(queue[ch]) <= RingCap
        /\ ackEpoch[ch] <= chEpoch[ch]

NoStaleEpochQueuedOrDeliveredInvariant ==
    \A ch \in Channels :
        /\ \A i \in 1..Len(queue[ch]) : queue[ch][i].epoch = chEpoch[ch]
        /\ (lastDelivered[ch].epoch > 0 /\ ~lastDelivered[ch].resetSeen) =>
               (lastDelivered[ch].epoch = ackEpoch[ch])

\* Action property verifying RestartCell(1) never alters Ch 2 (Cell 2 -> Cell 3)
\* and RestartCell(3) never alters Ch 1 (Cell 1 -> Cell 2)
CrossChannelNonInterferenceProperty ==
    [][ /\ (RestartCell(1) => (chEpoch'[2] = chEpoch[2] /\ queue'[2] = queue[2]))
        /\ (RestartCell(3) => (chEpoch'[1] = chEpoch[1] /\ queue'[1] = queue[1])) ]_vars

Spec == Init /\ [][Next]_vars

===========================================================================
