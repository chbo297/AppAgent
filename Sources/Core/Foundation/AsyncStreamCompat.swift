//
//  AsyncStreamCompat.swift
//  AppAgent
//

import Foundation

extension AsyncStream {
    /// Create a (stream, continuation) pair with backward compatibility for iOS < 17.
    static func makePair(
        bufferingPolicy: Continuation.BufferingPolicy = .unbounded
    ) -> (stream: AsyncStream, continuation: Continuation) {
        if #available(iOS 17.0, macOS 14.0, *) {
            return makeStream(bufferingPolicy: bufferingPolicy)
        } else {
            var cont: Continuation!
            let stream = AsyncStream(bufferingPolicy: bufferingPolicy) { continuation in
                cont = continuation
            }
            return (stream, cont)
        }
    }
}

extension AsyncThrowingStream where Failure == Error {
    /// Create a (stream, continuation) pair with backward compatibility for iOS < 17.
    static func makePair() -> (stream: AsyncThrowingStream, continuation: Continuation) {
        if #available(iOS 17.0, macOS 14.0, *) {
            return makeStream()
        } else {
            var cont: Continuation!
            let stream = AsyncThrowingStream { cont = $0 }
            return (stream, cont)
        }
    }
}
