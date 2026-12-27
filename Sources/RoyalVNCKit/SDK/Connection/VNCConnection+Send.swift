#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Client to Server Messages
extension VNCConnection {
	func startSendLoop() {
        logger.logDebug("Starting send loop")

		sendTask = Task(priority: taskPriority) {
			while !state.disconnectRequested,
                  connection.isReady {
				do {
					try await send()
				} catch {
					handleBreakingError(error)
				}
			}
		}
	}

    func sendFramebufferUpdateRequest() async throws {
        if settings.isAppleStandardEnabled {
            guard !state.incrementalUpdatesEnabled else { return }
            try await armAppleStandard(full: true)
            return
        }
		guard !state.disconnectRequested, connection.isReady, let framebuffer,
              !state.areContinuousUpdatesEnabled else {
            return
        }
        
		let incremental = state.incrementalUpdatesEnabled

		let fullFramebufferRegion = VNCRegion(location: .zero,
											  size: framebuffer.size)

		// Request next update
		try await sendFramebufferUpdateRequest(incremental: incremental,
											   region: fullFramebufferRegion)

		if !incremental {
			state.incrementalUpdatesEnabled = true
		}
	}

	func sendEnableContinuousUpdates() async throws {
		guard !settings.isAppleStandardEnabled, !settings.lowDataMode, let framebuffer,
              state.areContinuousUpdatesSupported,
              !state.areContinuousUpdatesEnabled else {
            return
        }

		let fullFramebufferRegion = VNCRegion(location: .zero,
											  size: framebuffer.size)

		try await sendEnableContinuousUpdates(enable: true,
											  region: fullFramebufferRegion)

		state.areContinuousUpdatesEnabled = true
	}
}

private extension VNCConnection {
	func send() async throws {
		guard !state.disconnectRequested, connection.isReady else { return }

        // Input is always sent immediately, independently of the picture request cadence.
        // Drain up to 64 pending messages into one encrypted record / socket write to avoid
        // serializing 120 Hz pointer/scroll bursts across individual NWConnection completions.
        let batch = clientToServerMessageQueue.drain(limit: 64)
        if batch.count == 1 {
            try await sendMessage(batch[0])
        } else if !batch.isEmpty {
            try await sendMessages(batch)
        } else {
            let delay = settings.isAppleStandardEnabled ? 60 : framebufferRequestGate.nextRequestDelay(policy: settings.framebufferRequestPolicy)
            await outboundWake.wait(seconds: max(0.000_001, delay))
        }
        if !state.disconnectRequested, !settings.isAppleStandardEnabled, settings.lowDataMode, framebufferRequestGate.takeRequest(policy: settings.framebufferRequestPolicy) {
            try await sendFramebufferUpdateRequest()
        }
	}

	func sendFramebufferUpdateRequest(incremental: Bool,
									  region: VNCRegion) async throws {
		let framebufferUpdateRequest = VNCProtocol.FramebufferUpdateRequest(incremental: incremental,
																			xPosition: region.location.x,
																			yPosition: region.location.y,
																			width: region.size.width,
																			height: region.size.height)

        (delegate as? VNCUpdateTimingObserver)?.framebufferUpdateRequested()
        (delegate as? VNCFramebufferStatisticsObserver)?.framebufferUpdateRequested(incremental: incremental)
		try await sendMessage(framebufferUpdateRequest)
	}

	func sendEnableContinuousUpdates(enable: Bool,
									 region: VNCRegion) async throws {
		let message = VNCProtocol.EnableContinuousUpdates(enable: enable,
														  xPosition: region.x,
														  yPosition: region.y,
														  width: region.width,
														  height: region.height)

		try await sendMessage(message)
	}

	func sendMessage(_ message: VNCSendableMessage) async throws {
		await outboundAccess.acquire()
        do {
            try await message.send(connection: connection)
            await outboundAccess.release()
        } catch {
            await outboundAccess.release()
            throw error
        }
	}

	func sendMessages(_ messages: [VNCSendableMessage]) async throws {
		let buffer = OutboundMessageBuffer(capacity: messages.count * 16)
		for message in messages {
			try await message.send(connection: buffer)
		}
		guard !buffer.data.isEmpty else { return }
		await outboundAccess.acquire()
		do {
			try await connection.write(data: buffer.data)
			await outboundAccess.release()
		} catch {
			await outboundAccess.release()
			throw error
		}
	}
}

private final class OutboundMessageBuffer: NetworkConnectionWriting {
	private(set) var data: Data
	init(capacity: Int) { data = Data(capacity: capacity) }
	func write(data chunk: Data) async throws { data.append(chunk) }
}
