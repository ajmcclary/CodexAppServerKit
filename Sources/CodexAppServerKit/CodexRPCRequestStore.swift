import Foundation

// SEARCH-HELPER: request store, pending continuations, exactly-once, removal-before-resume, lock
/// Sole owner of JSON-RPC request-side state for the Codex app-server client:
/// request-ID allocation, pending continuations, per-request metadata, and
/// timeout tasks, with exactly-once resolution enforced by removal-before-
/// resume.
///
/// **Request lifecycle.** The caller allocates an ID, registers a continuation
/// under it, and only then writes the frame, so a fast reply always finds its
/// request. From `register` on, the store owns the continuation, and the first
/// of these calls to reach it resumes it:
///
/// - ``resolveSuccess(id:result:)`` or ``resolveFailure(id:error:)``, for a
///   reply or a failed write
/// - ``cancelIfPresent(id:)``, when the caller gives up
/// - ``fireTimeout(id:after:poison:makeError:)``, when the deadline passes
/// - ``failAll(error:)``, when the transport is gone
///
/// Whichever comes later finds nothing pending and has no effect, so a late
/// reply is dropped. The store never touches the transport: it sends nothing on
/// cancellation, and invalidating a transport does not fail its requests.
///
/// **Concurrency.** Every method is synchronous and callable from any
/// isolation domain: all mutable state is serialized by `lock`, so the type is
/// `Sendable`. RepoPrompt's `CodexAppServerClient` still owns an instance and
/// drives it from a single actor, which keeps the lock uncontended, but that
/// confinement is now an ownership choice rather than a memory-safety
/// precondition. It used to be the latter, documented only in this comment:
/// the store handed out `Task.detached` timers while its three dictionaries
/// and the ID counter were plain unsynchronized properties, so any caller that
/// touched it from two domains corrupted Dictionary storage instead of
/// producing a diagnostic (this package's own `failAll` test did exactly that
/// — ThreadSanitizer reported a Swift access race in `register` and the suite
/// crashed intermittently with SIGSEGV / `unrecognized selector` aborts, or
/// hung).
///
/// **The lock is never held across a call-out.** Resuming a continuation,
/// cancelling a timeout task, and invoking `fireTimeout`'s `poison` closure
/// all run arbitrary caller code — and the production owner's `poison` closure
/// re-enters this store through `failAll`. Each method therefore takes the
/// state it needs under the lock, releases, and only then calls out. That
/// ordering also preserves the removal-before-resume rule that makes
/// resolution exactly-once.
public final class CodexRPCRequestStore: @unchecked Sendable {
	/// Creates an empty store whose first request ID is `"1"`.
	public init() {}

	/// The continuation a request suspends on. It returns the JSON-RPC `result`
	/// object or throws the error passed to whichever call ended the request.
	public typealias PendingContinuation = CheckedContinuation<[String: Any], Error>

	/// What the store remembers about a pending request, handed back to the
	/// `poison` closure of ``fireTimeout(id:after:poison:makeError:)``.
	public struct Metadata: Equatable {
		/// The JSON-RPC method, for diagnostics. The store does not interpret it.
		public let method: String
		/// ``CodexAppServerProcessTransport/generation`` when the request was sent.
		/// Pass it to ``CodexAppServerProcessTransport/invalidate(expectedGeneration:)``
		/// so a timeout cannot tear down a newer process.
		public let transportGeneration: UInt64

		public init(method: String, transportGeneration: UInt64) {
			self.method = method
			self.transportGeneration = transportGeneration
		}
	}

	/// Guards every stored property below. Non-recursive on purpose: a method
	/// that re-enters the store while holding it is a defect, and the
	/// call-out-after-unlock discipline is what prevents it.
	private let lock = NSLock()
	private var pendingContinuationsByID: [String: PendingContinuation] = [:]
	private var metadataByID: [String: Metadata] = [:]
	private var timeoutTasksByID: [String: Task<Void, Never>] = [:]
	private var nextRequestID = 1

	/// Allocates the next request ID, a decimal string unique within this store.
	///
	/// Send it as the frame's `id`. Replies are matched on the string form that
	/// ``CodexJSONRPCCodec/classify(_:)`` reports.
	public func makeRequestID() -> String {
		withLock {
			let value = nextRequestID
			nextRequestID += 1
			return String(value)
		}
	}

	/// Takes ownership of `continuation` until the request ends.
	///
	/// Call it before writing the frame, and do not resume the continuation
	/// yourself. If the write then fails, the request is still pending: end it
	/// with ``resolveFailure(id:error:)``.
	///
	/// Two cases leave the caller waiting unless you handle them:
	///
	/// - The task was cancelled before registration, so its cancellation handler
	///   found nothing to cancel. Check `Task.isCancelled` after registering and
	///   call ``cancelIfPresent(id:)``.
	/// - The transport went away before registration. ``failAll(error:)`` ends only
	///   the requests pending when it runs; it does not close the store.
	///
	/// - Parameters:
	///   - id: An ID from ``makeRequestID()`` that is not already pending.
	///     Registering over a pending ID abandons the earlier continuation.
	///   - metadata: Handed back if the request times out.
	///   - continuation: Resumed once, by whichever call ends the request.
	public func register(id: String, metadata: Metadata, continuation: PendingContinuation) {
		withLock {
			pendingContinuationsByID[id] = continuation
			metadataByID[id] = metadata
		}
	}

	/// Starts a deadline for a request. The timer is dropped when the request ends.
	///
	/// `onTimeout` only reports the deadline; it does not end the request. Have it
	/// call ``fireTimeout(id:after:poison:makeError:)``. It runs on a detached task
	/// and can run just as the request ends, which `fireTimeout` ignores, so do not
	/// tear anything down from `onTimeout` directly.
	///
	/// - Parameters:
	///   - id: The request the deadline applies to.
	///   - timeout: Seconds from now. Zero, negative, NaN and infinite values mean
	///     no deadline.
	///   - onTimeout: Receives `id` and `timeout` unchanged.
	public func scheduleTimeout(
		for id: String,
		after timeout: TimeInterval,
		onTimeout: @escaping @Sendable (String, TimeInterval) async -> Void
	) {
		guard let nanoseconds = Self.sleepNanoseconds(forTimeout: timeout) else { return }
		let task = Task.detached {
			try? await Task.sleep(nanoseconds: nanoseconds)
			// Cancelled means resolved or replaced. A replaced timer's request
			// can still be pending, so reporting here would end it early.
			guard !Task.isCancelled else { return }
			await onTimeout(id, timeout)
		}
		let previous = withLock { () -> Task<Void, Never>? in
			let previous = timeoutTasksByID[id]
			timeoutTasksByID[id] = task
			return previous
		}
		previous?.cancel()
	}

	/// Longest timeout honoured, in seconds (about 31.7 years). Longer finite
	/// timeouts are clamped to it; `UInt64(seconds * 1e9)` would trap above
	/// roughly 1.8e10 seconds.
	static let maxTimeoutSeconds: TimeInterval = 1_000_000_000

	/// Converts a caller-supplied timeout to a sleep length, or nil when there is
	/// no deadline to schedule: non-positive, NaN, or infinite (which callers use
	/// to mean "none").
	static func sleepNanoseconds(forTimeout timeout: TimeInterval) -> UInt64? {
		guard timeout > 0, timeout.isFinite else { return nil }
		return UInt64(min(timeout, maxTimeoutSeconds) * 1_000_000_000)
	}

	/// Resolves a pending request with a success result. Returns false when
	/// nothing is pending under the id (late/duplicate responses drop here).
	///
	/// - Parameters:
	///   - id: The ID from the reply.
	///   - result: Do not mutate objects reachable from it afterwards; the
	///     awaiting task reads them from its own isolation domain.
	@discardableResult
	public func resolveSuccess(id: String, result: [String: Any]) -> Bool {
		guard let continuation = take(id: id) else { return false }
		// UNSAFE ESCAPE — the response payload crosses an isolation boundary
		// here, and Swift 6 cannot prove it is safe.
		//
		// `CheckedContinuation.resume(returning:)` takes its value as `sending`
		// (SE-0430) and `[String: Any]` is not Sendable, so the compiler
		// requires proof that this call site holds the payload in a disconnected
		// region. `result` is an ordinary parameter, so it is merged into the
		// caller's region and no such proof exists. The proof-carrying spelling
		// is `sending result: [String: Any]`, which would push the obligation
		// onto callers where it belongs — but that changes a public signature,
		// which this migration is not permitted to do. The obligation is
		// therefore stated here instead of being checked.
		//
		// CALLER INVARIANT (this type cannot enforce it): nothing reachable from
		// `result` may be mutated once it is handed over, because the resumed
		// task reads it from another isolation domain. Note this is weaker than
		// "the caller must not retain it": `[String: Any]` is a value type, so
		// the dictionary structure is copied on handoff and only reference-typed
		// leaves stay shared. RepoPrompt's `CodexAppServerClient.route(_:)` does
		// still hold `result` (through the `json` object it was destructured
		// from) for the remainder of that function — that is fine, and it is why
		// the invariant is phrased as no-mutation rather than no-retention. Its
		// leaves are immutable `NSString`/`NSNumber`/`NSNull`/`NSArray`/
		// `NSDictionary` instances produced by `JSONSerialization`.
		//
		// What this store itself guarantees: it never reads, writes, stores, or
		// copies the payload. It arrives, it is forwarded to the continuation in
		// the next statement, and no reference to it survives this call.
		//
		// This is the same obligation that held before the migration — Swift 6
		// makes it visible rather than creating it. Exercised by
		// `testResolveSuccessPayloadSurvivesACrossDomainHandoff`.
		nonisolated(unsafe) let payload = result
		continuation.resume(returning: payload)
		return true
	}

	/// Ends a pending request by throwing `error` to its caller unchanged. Use it
	/// for a JSON-RPC error reply, a failed write, or a reply the codec reports as
	/// unroutable. Returns false when nothing is pending under the id.
	@discardableResult
	public func resolveFailure(id: String, error: Error) -> Bool {
		guard let continuation = take(id: id) else { return false }
		continuation.resume(throwing: error)
		return true
	}

	/// Timeout firing: removes all state for the id, invokes `poison` with
	/// the request's metadata while nothing has resumed yet (so the owner can
	/// tear the transport down first, exactly as the legacy inline path did),
	/// then resumes throwing `makeError(timeout)`. No-op when the request
	/// already resolved.
	///
	/// `poison` runs after the lock is released precisely because the owner's
	/// implementation re-enters this store (transport invalidation calls
	/// `failAll`); the removal above the release is what stops that re-entrant
	/// sweep from seeing — and double-resuming — this request.
	public func fireTimeout(
		id: String,
		after timeout: TimeInterval,
		poison: (Metadata) -> Void,
		makeError: (TimeInterval) -> Error
	) {
		let taken = withLock { () -> (continuation: PendingContinuation, metadata: Metadata?)? in
			// The task firing this call is the one being removed, so it is
			// dropped rather than cancelled.
			timeoutTasksByID.removeValue(forKey: id)
			guard let continuation = pendingContinuationsByID.removeValue(forKey: id) else {
				metadataByID.removeValue(forKey: id)
				return nil
			}
			return (continuation, metadataByID.removeValue(forKey: id))
		}
		guard let taken else { return }
		if let metadata = taken.metadata {
			poison(metadata)
		}
		taken.continuation.resume(throwing: makeError(timeout))
	}

	/// Cancels a pending request (task-cancellation path): its caller throws
	/// `CancellationError`. No-op when nothing is pending under the id.
	///
	/// This is local only. The server is not told and may finish the work, so
	/// expect a reply; ``resolveSuccess(id:result:)`` returns false for it.
	public func cancelIfPresent(id: String) {
		guard let continuation = take(id: id) else { return }
		continuation.resume(throwing: CancellationError())
	}

	/// Fails every pending request with `error` and cancels all timeout tasks
	/// (transport-invalidation path).
	///
	/// Call it after a successful
	/// ``CodexAppServerProcessTransport/invalidate(expectedGeneration:)``, which
	/// does not do this for you. It covers every generation in the store and
	/// does not reset request IDs. Requests registered afterwards are accepted,
	/// so stop sending first.
	public func failAll(error: Error) {
		let taken = withLock { () -> (tasks: [Task<Void, Never>], continuations: [PendingContinuation]) in
			let tasks = Array(timeoutTasksByID.values)
			let continuations = Array(pendingContinuationsByID.values)
			timeoutTasksByID.removeAll()
			pendingContinuationsByID.removeAll()
			metadataByID.removeAll()
			return (tasks, continuations)
		}
		for task in taken.tasks { task.cancel() }
		for continuation in taken.continuations {
			continuation.resume(throwing: error)
		}
	}

	private func take(id: String) -> PendingContinuation? {
		let taken = withLock { () -> (continuation: PendingContinuation?, timeoutTask: Task<Void, Never>?) in
			let timeoutTask = timeoutTasksByID.removeValue(forKey: id)
			metadataByID.removeValue(forKey: id)
			return (pendingContinuationsByID.removeValue(forKey: id), timeoutTask)
		}
		taken.timeoutTask?.cancel()
		return taken.continuation
	}

	/// Requests registered and not yet ended. A snapshot, for diagnostics and tests.
	public var pendingCount: Int { withLock { pendingContinuationsByID.count } }
	/// Timeouts scheduled and not yet dropped. A snapshot, for diagnostics and tests.
	public var timeoutTaskCount: Int { withLock { timeoutTasksByID.count } }
	/// The number the next ``makeRequestID()`` would use, without allocating it. For
	/// diagnostics and tests; another caller may take it first.
	public var peekNextRequestID: Int { withLock { nextRequestID } }

	private func withLock<Result>(_ body: () -> Result) -> Result {
		lock.lock()
		defer { lock.unlock() }
		return body()
	}
}
