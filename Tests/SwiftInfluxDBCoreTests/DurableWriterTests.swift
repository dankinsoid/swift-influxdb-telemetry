import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import SwiftInfluxDBCore
import Testing

@Suite("Durable InfluxDB writer", .serialized)
struct DurableWriterTests {

	let directory = FileManager.default.temporaryDirectory
		.appendingPathComponent("SwiftInfluxDBCoreTests")
		.appendingPathComponent(UUID().uuidString)

	/// `SwiftInfluxAPI` caches one writer per URL + org + bucket for the process lifetime, so every test needs its own bucket.
	func makeWriter(transport: RecordingTransport, bucket: String = UUID().uuidString, throttleInterval: UInt16 = 0) throws -> InfluxDBWriter {
		try InfluxDBWriter(options: makeOptions(transport: transport, bucket: bucket, throttleInterval: throttleInterval))
	}

	func makeOptions(transport: RecordingTransport, bucket: String = UUID().uuidString, throttleInterval: UInt16 = 0) throws -> BucketWriterOptions {
		var options = BucketWriterOptions(
			client: InfluxDBClient(url: "https://influx.example", token: "unused", options: .init(precision: .s)),
			org: "org",
			bucket: bucket,
			batchSize: 2,
			throttleInterval: throttleInterval
		)
		options.precision = .s
		options.outbox = try DurableOutbox(
			directory: directory,
			transport: transport,
			sleep: { _ in try await Task.sleep(nanoseconds: 60 * 1_000_000_000) }
		)
		return options
	}

	static func point(_ value: Int, at seconds: Int = 1_700_000_000) -> InfluxDBClient.Point {
		InfluxDBClient.Point("events")
			.addTag(key: "event_name", value: "Tap")
			.addField(key: "value", value: .int(value))
			.time(time: .date(Date(timeIntervalSince1970: TimeInterval(seconds))))
	}

	// MARK: - Basic

	@Test func pointsReachTheTransportAsLineProtocolBatches() async throws {
		let transport = RecordingTransport()
		let writer = try makeWriter(transport: transport)
		writer.write(points: [Self.point(1), Self.point(2), Self.point(3)])

		#expect(await eventually { transport.delivered.count == 2 })
		#expect(transport.delivered == [
			"events,event_name=Tap value=1i 1700000000\nevents,event_name=Tap value=2i 1700000000",
			"events,event_name=Tap value=3i 1700000000",
		])
		#expect(await eventually { files(in: directory).isEmpty })
	}

	@Test func flushStoresBufferedPointsBeforeTheThrottleFires() async throws {
		let transport = RecordingTransport()
		let options = try makeOptions(transport: transport, throttleInterval: 3600)
		let writer = InfluxDBWriter(options: options)
		writer.write(points: [Self.point(1)])
		try await Task.sleep(nanoseconds: 50_000_000)
		#expect(transport.delivered.isEmpty)

		await options.flush()
		#expect(transport.delivered == ["events,event_name=Tap value=1i 1700000000"])
	}

	// MARK: - Offline

	@Test func offlineBatchesStayOnDiskAndAnotherProcessDeliversThem() async throws {
		let offline = RecordingTransport(failing: true)
		let writer = try makeWriter(transport: offline)
		writer.write(points: [Self.point(1), Self.point(2), Self.point(3)])
		#expect(await eventually { files(in: directory).count == 2 })

		// The writer cache pins the first outbox for the process lifetime, so the relaunch reads a copy of its directory.
		let relaunched = directory.appendingPathExtension("relaunch")
		try FileManager.default.copyItem(at: directory, to: relaunched)
		let online = RecordingTransport()
		let outbox = try DurableOutbox(directory: relaunched, transport: online)
		await outbox.flush()

		#expect(online.delivered == [
			"events,event_name=Tap value=1i 1700000000\nevents,event_name=Tap value=2i 1700000000",
			"events,event_name=Tap value=3i 1700000000",
		])
		#expect(files(in: relaunched).isEmpty)
	}

	// MARK: - Transport

	@Test func writeTransportFollowsRuntimeEndpointChanges() async throws {
		let endpoint = TelemetryEndpoint.influxDB(url: URL(string: "https://influx.example")!, token: "old")
		let configuration = URLSessionConfiguration.ephemeral
		configuration.protocolClasses = [StubURLProtocol.self]
		let transport = InfluxDBWriteTransport(
			endpoint: endpoint,
			org: "TransferMusic",
			bucket: "TransferMusic",
			precision: .ms,
			session: URLSession(configuration: configuration)
		)
		StubURLProtocol.reset(status: 204)
		try await transport.deliver(Data("events value=1i 1".utf8))
		endpoint.update {
			$0.url = URL(string: "https://transfermusic.art/telemetry")!
			$0.influxDBToken = "new"
		}
		try await transport.deliver(Data("events value=1i 1".utf8))

		let requests = StubURLProtocol.requests
		#expect(requests.map(\.url?.absoluteString) == [
			"https://influx.example/api/v2/write?org=TransferMusic&bucket=TransferMusic&precision=ms",
			"https://transfermusic.art/telemetry/api/v2/write?org=TransferMusic&bucket=TransferMusic&precision=ms",
		])
		#expect(requests.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Token old", "Token new"])
	}

	@Test func influxDBTokenRoundTrips() {
		var value = TelemetryEndpoint.Value(url: URL(string: "https://influx.example")!)
		#expect(value.influxDBToken == nil)
		value.influxDBToken = "abc"
		#expect(value.authorization == "Token abc")
		#expect(value.influxDBToken == "abc")
		value.setBasicAuthorization(user: "u", password: "p")
		#expect(value.influxDBToken == nil)
	}
}

final class RecordingTransport: TelemetryTransport, @unchecked Sendable {

	private let lock = NSLock()
	private let failing: Bool
	private var batches: [String] = []

	init(failing: Bool = false) {
		self.failing = failing
	}

	var delivered: [String] {
		lock.lock()
		defer { lock.unlock() }
		return batches
	}

	func deliver(_ batch: Data) async throws {
		if failing {
			throw URLError(.notConnectedToInternet)
		}
		record(batch)
	}

	private func record(_ batch: Data) {
		lock.lock()
		defer { lock.unlock() }
		batches.append(String(decoding: batch, as: UTF8.self))
	}
}

final class StubURLProtocol: URLProtocol {

	private static let lock = NSLock()
	nonisolated(unsafe) private static var status = 200
	nonisolated(unsafe) private static var recorded: [URLRequest] = []

	static var requests: [URLRequest] {
		lock.lock()
		defer { lock.unlock() }
		return recorded
	}

	static func reset(status: Int) {
		lock.lock()
		defer { lock.unlock() }
		self.status = status
		recorded = []
	}

	override class func canInit(with _: URLRequest) -> Bool { true }
	override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

	override func startLoading() {
		Self.lock.lock()
		Self.recorded.append(request)
		let status = Self.status
		Self.lock.unlock()
		let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
		client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
		client?.urlProtocolDidFinishLoading(self)
	}

	override func stopLoading() {}
}

func files(in directory: URL) -> [String] {
	((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
}

func eventually(timeout: TimeInterval = 3, _ condition: () async -> Bool) async -> Bool {
	let deadline = Date().addingTimeInterval(timeout)
	while Date() < deadline {
		if await condition() { return true }
		try? await Task.sleep(nanoseconds: 5_000_000)
	}
	return await condition()
}
