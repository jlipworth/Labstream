-------------------- MODULE DownloadsPresentationCheck ---------------------
\* Compare the operators used in admission and status with observations from
\* DownloadsFormalModelStatusTests.presentationMatchesModel. Missing inputs
\* are a failure, even if every remaining result matches.
EXTENDS DownloadsStatusPhase, DownloadsPresentationTable

CONSTANT Mutation
ASSUME Mutation \in {"none", "ignoreReady", "rawToolbar", "ignoreQueuePause"}

PhaseInputs ==
    Lifecycles \X BOOLEAN \X BOOLEAN \X BOOLEAN
    \X {"none", "staticByteRange", "liveForwardOnly", "serverPrepThenStatic"} \X BOOLEAN
    \X {"none", "queued", "ready", "finalizing"} \X {"none", "partial", "done"} \X BOOLEAN

QueueInputs ==
    Lifecycles \X AdmissionIntents \X BOOLEAN \X BOOLEAN \X BOOLEAN \X BOOLEAN
    \X {"none", "paused", "downloading"}

Covers(observations, inputs, width) ==
    /\ \A obs \in observations : Len(obs) = width
    /\ Cardinality(observations) = Cardinality(inputs)
    /\ {obs[1] : obs \in observations} = inputs

ASSUME /\ Covers(PhaseObservations, PhaseInputs, 3)
       /\ Covers(QueueObservations, QueueInputs, 6)

\* Each initial state contains one Swift observation, so a counterexample
\* identifies the exact input, expected name and active-work flag or controls.
VARIABLE sample
Init == sample \in PhaseObservations \cup QueueObservations
Spec == Init /\ [][FALSE]_sample

PhaseMatches ==
    Len(sample) = 3 =>
        LET x == sample[1]
            prep == IF Mutation = "ignoreReady" /\ x[7] = "ready" THEN "none" ELSE x[7]
            phase == PhaseOf(x[1], x[2], x[3], x[4], x[5], x[6], prep, x[8], x[9])
        IN sample = <<x, phase, phase \in ActiveWorkPhases>>

QueueMatches ==
    Len(sample) = 6 =>
        LET x == sample[1]
            s == [lifecycle |-> x[1], admissionIntent |-> x[2]]
            paused == x[3]
            exempt == x[4]
            retrying == x[5]
            other == {x[7]} \ {"none"}
            status == IF Mutation = "rawToolbar" THEN StatusOf(s.lifecycle)
                      ELSE ToolbarStatus(s, paused, retrying)
        IN sample = <<x, StatusOf(s.lifecycle), WaitingIn(s),
                      WaitingCaption(s, paused, exempt),
                      RowActions(s, paused /\ Mutation # "ignoreQueuePause", exempt, retrying, x[6]),
                      QueueAction({status} \cup other, paused)>>
=============================================================================
