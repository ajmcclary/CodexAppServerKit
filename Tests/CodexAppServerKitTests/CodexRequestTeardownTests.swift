import CodexAppServerKit
import Foundation
import XCTest

/// Request store and transport driven together through one host lifecycle,
/// using public imports only and no child process.
final class CodexRequestTeardownTests: XCTestCase {
	/// Keep `cancelThenShutDown()` below in step with the README's
	/// "Cancelling requests and shutting down" example.
	func testReadmeTeardownExample() async throws {
		let log = try await cancelThenShutDown()
		XCTAssertEqual(log, [
			"request 1: cancelled",
			"late reply to 1 accepted: false",
			"request 2: transport closed",
			"pending: 0, has process: false"
		])
	}

	/// A cancelled request's late reply must not disturb a request still in
	/// flight, and shutdown must end only that one. Each step waits for the
	/// previous one, so the order does not depend on scheduling.
	func testCancelThenLateReplyThenShutdownCompletesEachRequestOnce() async throws {
		let written = Recorder<Data>()
		let completions = Recorder<String>()
		let (transport, pipes) = makeTransport { _, frame in written.append(frame) }
		defer { withExtendedLifetime(pipes) {} }
		let generation = transport.generation
		let store = CodexRPCRequestStore()

		func start(_ id: String) async -> Task<Void, Never> {
			let (registrations, registered) = AsyncStream.makeStream(of: Void.self)
			let call = Task {
				do {
					_ = try await withTaskCancellationHandler {
						try await withCheckedThrowingContinuation { (continuation: CodexRPCRequestStore.PendingContinuation) in
							store.register(
								id: id,
								metadata: .init(method: "example/run", transportGeneration: generation),
								continuation: continuation
							)
							registered.yield()
						}
					} onCancel: {
						store.cancelIfPresent(id: id)
					}
					completions.append("\(id) succeeded")
				} catch is CancellationError {
					completions.append("\(id) cancelled")
				} catch is TransportClosed {
					completions.append("\(id) closed")
				} catch {
					completions.append("\(id) unexpected \(error)")
				}
			}
			for await _ in registrations { break }
			store.scheduleTimeout(for: id, after: 60) { id, timeout in
				store.fireTimeout(
					id: id,
					after: timeout,
					poison: { _ in completions.append("\(id) poisoned") },
					makeError: { _ in CocoaError(.userCancelled) }
				)
			}
			return call
		}

		let cancelledID = store.makeRequestID()
		let openID = store.makeRequestID()
		let cancelled = await start(cancelledID)
		let open = await start(openID)
		for id in [cancelledID, openID] {
			try transport.writeFrame(CodexJSONRPCCodec.frame(["id": id, "method": "example/run"]))
		}
		XCTAssertEqual(store.pendingCount, 2)
		XCTAssertEqual(store.timeoutTaskCount, 2)

		cancelled.cancel()
		await cancelled.value
		XCTAssertEqual(completions.values, ["1 cancelled"])
		XCTAssertEqual(store.pendingCount, 1)
		XCTAssertEqual(store.timeoutTaskCount, 1, "Cancellation drops only its own timer")
		XCTAssertEqual(written.values.count, 2, "Cancellation writes nothing to the server")

		XCTAssertFalse(try resolveReply(to: cancelledID, in: store), "The late reply finds nothing pending")
		XCTAssertEqual(store.pendingCount, 1, "The late reply leaves the other request alone")
		XCTAssertTrue(transport.hasProcess, "The late reply leaves the transport alone")

		let snapshot = try XCTUnwrap(transport.invalidate(expectedGeneration: generation))
		XCTAssertNotNil(snapshot.process)
		XCTAssertEqual(store.pendingCount, 1, "Invalidation leaves pending requests to the owner")
		store.failAll(error: TransportClosed())
		await open.value

		XCTAssertFalse(try resolveReply(to: openID, in: store), "A reply after shutdown is dropped too")
		XCTAssertEqual(completions.values, ["1 cancelled", "2 closed"])
		XCTAssertEqual(store.pendingCount, 0)
		XCTAssertEqual(store.timeoutTaskCount, 0)
		XCTAssertFalse(transport.hasProcess)
		XCTAssertNil(transport.invalidate(expectedGeneration: generation), "There is nothing left to tear down")
		XCTAssertThrowsError(try transport.writeFrame(Data("{}\n".utf8))) { error in
			XCTAssertTrue(error is CodexAppServerProcessTransport.WriteFailure)
		}
		XCTAssertEqual(written.values.count, 2)
		// `snapshot` is deliberately not reaped: its pid is a placeholder.
	}

	/// Routes a reply from bytes, as a stdout chunk would arrive.
	private func resolveReply(to id: String, in store: CodexRPCRequestStore) throws -> Bool {
		var decoder = CodexJSONStreamDecoder()
		let chunk = try CodexJSONRPCCodec.frame(["id": id, "result": ["ok": true]])
		for case .object(let json) in decoder.ingest(chunk) {
			if case .response(let replyID, let result)? = CodexJSONRPCCodec.classify(json) {
				XCTAssertEqual(replyID, id)
				return store.resolveSuccess(id: replyID, result: result)
			}
		}
		XCTFail("The reply did not decode")
		return false
	}

	/// The returned pipes must outlive the transport's use of their descriptors.
	private func makeTransport(
		write: @escaping (Int32, Data) throws -> Void
	) -> (CodexAppServerProcessTransport, [Pipe]) {
		let pipes = [Pipe(), Pipe(), Pipe()]
		let transport = CodexAppServerProcessTransport(
			writeFrameHandler: write,
			livenessProbe: { _ in true },
			readPreflight: { _, _ in }
		)
		transport.debugInstallProcess(SpawnedProcess(
			pid: -1,
			stdin: pipes[0].fileHandleForWriting,
			stdinDescriptor: pipes[0].fileHandleForWriting.fileDescriptor,
			stdout: pipes[1].fileHandleForReading,
			stderr: pipes[2].fileHandleForReading
		))
		return (transport, pipes)
	}

	private final class Recorder<Element: Sendable>: @unchecked Sendable {
		private let lock = NSLock()
		private var recorded: [Element] = []
		func append(_ element: Element) { lock.withLock { recorded.append(element) } }
		var values: [Element] { lock.withLock { recorded } }
	}
}

// MARK: - README example

struct TransportClosed: Error {}

/// Sends one request and reports how it ended.
func outcome(of id: String, in requests: CodexRPCRequestStore, generation: UInt64,
             onRegistered: @Sendable () -> Void) async -> String {
    do {
        _ = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CodexRPCRequestStore.PendingContinuation) in
                requests.register(id: id, metadata: .init(method: "example/run", transportGeneration: generation),
                                  continuation: continuation)
                // A cancellation that came before `register` found nothing to cancel.
                if Task.isCancelled { requests.cancelIfPresent(id: id) }
                onRegistered()
            }
        } onCancel: {
            requests.cancelIfPresent(id: id)
        }
        return "succeeded"
    } catch is CancellationError {
        return "cancelled"
    } catch is TransportClosed {
        return "transport closed"
    } catch {
        return "failed: \(error)"
    }
}

func cancelThenShutDown() async throws -> [String] {
    // A stand-in for `spawn`: pipes with no child behind them.
    let (input, output, errors) = (Pipe(), Pipe(), Pipe())
    let transport = CodexAppServerProcessTransport(
        writeFrameHandler: { _, _ in }, livenessProbe: { _ in true }, readPreflight: { _, _ in })
    transport.debugInstallProcess(SpawnedProcess(
        pid: -1, stdin: input.fileHandleForWriting,
        stdinDescriptor: input.fileHandleForWriting.fileDescriptor,
        stdout: output.fileHandleForReading, stderr: errors.fileHandleForReading))

    let requests = CodexRPCRequestStore()
    let generation = transport.generation
    let (first, second) = (requests.makeRequestID(), requests.makeRequestID())
    var log: [String] = []

    // Register both requests, then write them.
    let (registrations, registered) = AsyncStream.makeStream(of: Void.self)
    let firstCall = Task { await outcome(of: first, in: requests, generation: generation) { registered.yield() } }
    let secondCall = Task { await outcome(of: second, in: requests, generation: generation) { registered.yield() } }
    var waiting = registrations.makeAsyncIterator()
    for _ in 1...2 { await waiting.next() }
    for id in [first, second] {
        do {
            try transport.writeFrame(CodexJSONRPCCodec.frame(["jsonrpc": "2.0", "id": id, "method": "example/run"]))
        } catch {
            requests.resolveFailure(id: id, error: error)
        }
    }

    // Cancel the first. Its reply arrives anyway and is dropped.
    firstCall.cancel()
    log.append("request \(first): \(await firstCall.value)")
    if case .response(let id, let result)? = CodexJSONRPCCodec.classify(["id": first, "result": ["ok": true]]) {
        log.append("late reply to \(id) accepted: \(requests.resolveSuccess(id: id, result: result))")
    }

    // Shut down: invalidate, fail what is pending, then reap.
    if let snapshot = transport.invalidate(expectedGeneration: generation) {
        requests.failAll(error: TransportClosed())
        // With a spawned child, reap it here. Never do this with a test double:
        // await CodexAppServerProcessTransport.finishTermination(snapshot, terminationPolicy: .default)
        _ = snapshot
    }
    log.append("request \(second): \(await secondCall.value)")
    log.append("pending: \(requests.pendingCount), has process: \(transport.hasProcess)")
    return log
}
