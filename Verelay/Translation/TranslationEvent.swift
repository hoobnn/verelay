import Foundation

/// What a translation service reports, in the one vocabulary every client
/// translates its own protocol into. The board, the audio router, the
/// recorder and the call agent know only this.
nonisolated enum TranslationEvent: Sendable {
    struct Identity: Sendable, Hashable {
        var streamID: String
        var itemID: String?
        var responseID: String?
        var audioMS: Int?
        init(streamID: String, itemID: String? = nil, responseID: String? = nil, audioMS: Int? = nil) {
            self.streamID = streamID; self.itemID = itemID
            self.responseID = responseID; self.audioMS = audioMS
        }
    }

    indirect case identified(Identity, TranslationEvent)
    case itemLinked(output: String, source: String)
    case responseFinished(String)
    case responseOpened
    case streamStarted(String)

    var payload: TranslationEvent {
        if case .identified(_, let event) = self { return event.payload }
        return self
    }

    /// Cumulative source-language transcript; replaces what came before.
    /// Only older models emit this; q3.8 sends `transcriptDelta`.
    case transcript(String)
    /// True incremental source-language transcript, appended to what came
    /// before.
    case transcriptDelta(String)
    /// Final source-language transcript for one utterance.
    case transcriptComplete(String)
    /// Cumulative translation; replaces what came before. Only older models
    /// emit this; q3.8 sends `translationDelta`.
    case translation(String)
    /// True incremental translation text, appended to what came before.
    case translationDelta(String)
    /// Final translation for one utterance.
    case translationComplete(String)
    /// Synthesised audio, 24 kHz mono Int16, only when `wantsAudio`.
    case audio(Data)
    case audioComplete
    /// The transport dropped without closing each outstanding response.
    case audioStreamEnded
    case speechStarted
    case speechStopped
    case sessionReady
    case finished
    case failed(String)
}

/// Whose voice the synthesised translation speaks in. Services differ in what
/// they offer; each client maps this onto the nearest thing it has.
nonisolated enum TranslationVoice: Sendable, Equatable {
    /// The service's stock voice, or the one named in Settings.
    case preset
    /// Clone once at the top of the session and reuse that timbre.
    /// Suits one speaker holding the floor.
    case cloneOnce
    /// Re-clone before every reply, so the timbre tracks whoever is
    /// currently talking. Suits two or more speakers on one stream.
    case cloneEachReply
    /// A voice trained ahead of time, by its ID.
    case cloned(id: String)
}
