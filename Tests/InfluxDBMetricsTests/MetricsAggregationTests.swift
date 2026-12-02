import Foundation
@testable import InfluxDBMetrics
import Testing

@Suite("MetricsAggregation")
struct MetricsAggregationTests {

	let writer = RecordingWriter()
	let clock = TestClock()

	func makeFactory(labels: Set<String> = ["agg_timer", "agg_gauge", "agg_counter"], maxKeys: Int = 100) -> InfluxDBMetricsFactory {
		InfluxDBMetricsFactory(
			writer: writer,
			dimensionsLabelsAsTags: ["env", "service"],
			dimensions: [("env", "test")],
			identifyingPolicy: .byLabel,
			aggregation: MetricsAggregation(
				labels: labels,
				maxKeys: maxKeys,
				excludedDimensions: ["traceID", "spanID"],
				now: { [clock] in clock.now }
			)
		)
	}

	// MARK: - Stats

	@Test func timerKeepsIntegerFields() throws {
		let factory = makeFactory()
		let timer = factory.makeTimer(label: "agg_timer", dimensions: [("service", "spotify"), ("transferID", "t1")])
		for value: Int64 in [10, 20, 40] {
			timer.recordNanoseconds(value)
		}
		#expect(writer.lines.isEmpty)
		factory.aggregator?.flush()

		let line = try #require(writer.lines.only)
		#expect(line.measurement == "agg_timer")
		#expect(line.tags == ["env": "test", "service": "spotify", "telemetry_type": "metrics"])
		#expect(line.fields == ["transferID": "\"t1\"", "value": "23i", "min": "10i", "max": "40i", "count": "3i"])
		#expect(line.raw.contains("count=3i"))
	}

	@Test func gaugeKeepsFloatValueAndIntegerCount() throws {
		let factory = makeFactory()
		let gauge = factory.makeRecorder(label: "agg_gauge", dimensions: [], aggregate: false)
		gauge.record(0.5)
		gauge.record(1.0)
		factory.aggregator?.flush()

		let line = try #require(writer.lines.only)
		#expect(line.fields == ["value": "0.75", "min": "0.5", "max": "1.0", "count": "2i"])
	}

	@Test func nonFiniteSampleIsWrittenUnaggregated() {
		let factory = makeFactory()
		let gauge = factory.makeRecorder(label: "agg_gauge", dimensions: [], aggregate: false)
		gauge.record(.nan)
		#expect(writer.singlePoints == 1)
		#expect(factory.aggregator?.pendingKeysCount == 0)
	}

	// MARK: - Keys

	@Test func fieldDimensionsSplitKeysAndSurvive() {
		let factory = makeFactory()
		for transferID in ["t1", "t2", "t1"] {
			factory.makeTimer(label: "agg_timer", dimensions: [("transferID", transferID), ("userID", "u1")]).recordNanoseconds(5)
		}
		factory.aggregator?.flush()

		let lines = writer.lines.sorted { $0.fields["transferID"]! < $1.fields["transferID"]! }
		#expect(lines.map { $0.fields["transferID"] } == ["\"t1\"", "\"t2\""])
		#expect(lines.map { $0.fields["userID"] } == ["\"u1\"", "\"u1\""])
		#expect(lines.map { $0.fields["count"] } == ["2i", "1i"])
	}

	@Test func volatileDimensionsAreDroppedFromKeyAndPoint() throws {
		let factory = makeFactory()
		for traceID in ["a", "b", "c"] {
			factory.makeTimer(label: "agg_timer", dimensions: [("traceID", traceID), ("spanID", traceID)]).recordNanoseconds(1)
		}
		factory.aggregator?.flush()

		let line = try #require(writer.lines.only)
		#expect(line.fields["count"] == "3i")
		#expect(line.fields["traceID"] == nil && line.fields["spanID"] == nil)
		#expect(line.tags["traceID"] == nil && line.tags["spanID"] == nil)
	}

	@Test func timestampIsLastObservation() throws {
		let factory = makeFactory()
		let timer = factory.makeTimer(label: "agg_timer", dimensions: [])
		clock.now = Date(timeIntervalSince1970: 1000)
		timer.recordNanoseconds(1)
		clock.now = Date(timeIntervalSince1970: 1042)
		timer.recordNanoseconds(1)
		clock.now = Date(timeIntervalSince1970: 1060)
		factory.aggregator?.flush()

		let line = try #require(writer.lines.only)
		#expect(line.timestamp == "1042000000000")
	}

	// MARK: - Counters

	@Test func counterValueIsProcessWideRunningTotal() throws {
		let factory = makeFactory()
		let a = factory.makeCounter(label: "agg_counter", dimensions: [("transferID", "a")])
		let b = factory.makeCounter(label: "agg_counter", dimensions: [("transferID", "b")])
		a.increment(by: 1)
		a.increment(by: 1)
		b.increment(by: 3)
		factory.aggregator?.flush()

		let byID = Dictionary(uniqueKeysWithValues: writer.lines.map { ($0.fields["transferID"]!, $0.fields) })
		#expect(byID["\"a\""] == ["transferID": "\"a\"", "value": "2i", "sum": "2i", "count": "2i"])
		#expect(byID["\"b\""] == ["transferID": "\"b\"", "value": "5i", "sum": "3i", "count": "1i"])

		writer.reset()
		a.increment(by: -1)
		factory.aggregator?.flush()
		let line = try #require(writer.lines.only)
		#expect(line.fields == ["transferID": "\"a\"", "value": "4i", "sum": "-1i", "count": "1i"])
	}

	// MARK: - Flushing

	@Test func reachingKeyCapFlushesEverythingAndCountsOverflow() throws {
		let factory = makeFactory(maxKeys: 2)
		for id in ["1", "2", "3"] {
			factory.makeTimer(label: "agg_timer", dimensions: [("transferID", id)]).recordNanoseconds(7)
		}

		#expect(writer.batches.count == 1)
		let flushed = writer.lines
		#expect(flushed.filter { $0.measurement == "agg_timer" }.count == 2)
		let overflow = try #require(flushed.first { $0.measurement == "influxdb_metrics_aggregation_overflows" })
		#expect(overflow.fields == ["value": "1i"])
		#expect(overflow.tags["env"] == "test")
		#expect(factory.aggregator?.pendingKeysCount == 1)

		factory.aggregator?.flush()
		#expect(writer.lines.filter { $0.measurement == "agg_timer" }.count == 3)
	}

	@Test func flushWritesOneBatch() {
		let factory = makeFactory()
		for id in ["1", "2", "3"] {
			factory.makeTimer(label: "agg_timer", dimensions: [("transferID", id)]).recordNanoseconds(7)
		}
		factory.aggregator?.flush()
		#expect(writer.batches.map(\.count) == [3])
		#expect(writer.singlePoints == 0)

		factory.aggregator?.flush()
		#expect(writer.batches.count == 1)
	}

	@Test func shutdownFlushesAndSwitchesToPassthrough() throws {
		let factory = makeFactory()
		let timer = factory.makeTimer(label: "agg_timer", dimensions: [])
		timer.recordNanoseconds(3)
		factory.aggregator?.shutdown()
		#expect(writer.lines.only?.fields["count"] == "1i")

		writer.reset()
		timer.recordNanoseconds(9)
		let line = try #require(writer.lines.only)
		#expect(line.fields == ["value": "9i"])
		#expect(writer.singlePoints == 1)
	}

	// MARK: - Passthrough

	@Test func unlistedLabelIsWrittenPerObservation() {
		let factory = makeFactory()
		let timer = factory.makeTimer(label: "other_timer", dimensions: [("transferID", "t1")])
		timer.recordNanoseconds(3)
		timer.recordNanoseconds(4)
		#expect(writer.singlePoints == 2)
		#expect(writer.lines.map(\.fields) == [["transferID": "\"t1\"", "value": "3i"], ["transferID": "\"t1\"", "value": "4i"]])
		#expect(factory.aggregator?.pendingKeysCount == 0)
	}

	@Test func factoryWithoutAggregationWritesPerObservation() {
		let factory = InfluxDBMetricsFactory(writer: writer, identifyingPolicy: .byLabel)
		#expect(factory.aggregator == nil)
		factory.makeTimer(label: "agg_timer", dimensions: []).recordNanoseconds(1)
		#expect(writer.singlePoints == 1)
	}
}

// MARK: - Fixtures

final class TestClock: @unchecked Sendable {

	private let lock = NSLock()
	private var date = Date(timeIntervalSince1970: 0)

	var now: Date {
		get { lock.withLock { date } }
		set { lock.withLock { date = newValue } }
	}
}

final class RecordingWriter: InfluxDBPointsWriter, @unchecked Sendable {

	private let lock = NSLock()
	private var _batches: [[String]] = []
	// nil: a point line protocol cannot carry, e.g. NaN-only fields.
	private var _singles: [String?] = []

	var batches: [[String]] {
		lock.withLock { _batches }
	}

	var singlePoints: Int {
		lock.withLock { _singles.count }
	}

	var lines: [Line] {
		lock.withLock { (_batches.flatMap { $0 } + _singles.compactMap { $0 }).map(Line.init) }
	}

	func write(point: InfluxDBClient.Point, measurementID: UUID) {
		let line = try! point.toLineProtocol()
		lock.withLock { _singles.append(line) }
	}

	func write(points: [InfluxDBClient.Point]) {
		let lines = points.map { try! $0.toLineProtocol()! }
		lock.withLock { _batches.append(lines) }
	}

	func close(measurementID: UUID) {}

	func reset() {
		lock.withLock {
			_batches = []
			_singles = []
		}
	}
}

/// Minimal line-protocol split; test values carry no spaces, commas or equal signs.
struct Line {

	let raw: String
	let measurement: String
	let tags: [String: String]
	let fields: [String: String]
	let timestamp: String

	init(_ raw: String) {
		self.raw = raw
		let parts = raw.split(separator: " ").map(String.init)
		precondition(parts.count == 3, "Unexpected line: \(raw)")
		let head = parts[0].split(separator: ",").map(String.init)
		measurement = head[0]
		tags = Self.pairs(head.dropFirst())
		fields = Self.pairs(parts[1].split(separator: ",").map(String.init))
		timestamp = parts[2]
	}

	private static func pairs(_ items: some Sequence<String>) -> [String: String] {
		Dictionary(uniqueKeysWithValues: items.map { item in
			let pair = item.split(separator: "=", maxSplits: 1).map(String.init)
			return (pair[0], pair[1])
		})
	}
}

extension Array {

	var only: Element? {
		count == 1 ? first : nil
	}
}
