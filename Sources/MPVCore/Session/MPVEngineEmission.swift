package struct MPVEngineEmission: Sendable {

    package let generation: UInt64?
    package let update: MPVEngineUpdate
    package let snapshot: MPVSessionSnapshot

    package init(generation: UInt64?, update: MPVEngineUpdate, snapshot: MPVSessionSnapshot) {
        self.generation = generation
        self.update = update
        self.snapshot = snapshot
    }
}

package enum MPVEngineDelivery: Sendable {

    case observersOnly
    case presentation(MPVSession.Sink)
    // Release the sink while retaining the ordering boundary for queued work.
    case finished
}
