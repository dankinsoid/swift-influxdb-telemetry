import Foundation
import InfluxDBSwift
import SwiftInfluxDBCore

/// Fields: samples `value` (mean), `min`, `max`, `count`; counters `value` (running total), `sum`, `count`.
/// Timestamp is the key's last observation: keys differing only in field dimensions share a series.
public struct MetricsAggregation: Sendable {

	public var labels: Set<String>
	/// Reaching it flushes every pending key at once; nothing is dropped.
	public var maxKeys: Int
	/// Dimensions dropped from both the aggregation key and the point, e.g. per-request trace ids.
	public var excludedDimensions: Set<String>
	/// Counter written per overflow flush, not aggregated.
	public var overflowLabel: String
	public var now: @Sendable () -> Date

	public init(
		labels: Set<String>,
		maxKeys: Int = 5000,
		excludedDimensions: Set<String> = [],
		overflowLabel: String = "influxdb_metrics_aggregation_overflows",
		now: @escaping @Sendable () -> Date = { Date() }
	) {
		precondition(maxKeys > 0, "maxKeys must be positive")
		self.labels = labels
		self.maxKeys = maxKeys
		self.excludedDimensions = excludedDimensions
		self.overflowLabel = overflowLabel
		self.now = now
	}
}

/// Has no timer: the owner calls ``flush()`` per window and ``shutdown()`` before the writer stops.
public final class InfluxDBMetricsAggregator: Sendable {

	public let configuration: MetricsAggregation
	private let writer: InfluxDBPointsWriter
	private let labelsAsTags: LabelsSet
	private let dimensions: [(String, String)]
	private let state = NIOLockedValueBox(State())

	init(
		configuration: MetricsAggregation,
		writer: InfluxDBPointsWriter,
		labelsAsTags: LabelsSet,
		dimensions: [(String, String)]
	) {
		self.configuration = configuration
		self.writer = writer
		self.labelsAsTags = labelsAsTags
		self.dimensions = dimensions
	}

	public var pendingKeysCount: Int {
		state.withLockedValue { $0.entries.count }
	}

	/// Writes every pending aggregate as one batch.
	public func flush() {
		let entries = state.withLockedValue { $0.drain() }
		write(entries, overflows: nil)
	}

	/// Flushes and stops aggregating: later observations are written one point each.
	public func shutdown() {
		let entries = state.withLockedValue { state in
			state.isShutDown = true
			return state.drain()
		}
		write(entries, overflows: nil)
	}

	func aggregates(label: String) -> Bool {
		configuration.labels.contains(label)
	}

	/// Returns `false` when the caller must write the observation itself.
	func record(label: String, type: String, dimensions: [(String, String)], observation: Observation) -> Bool {
		// Line protocol has no NaN/inf: such a sample would poison min/max/mean of the whole window.
		if case let .sample(.double(value)) = observation, !value.isFinite {
			return false
		}
		let date = configuration.now()
		let key = AggregationKey(
			label: label,
			type: type,
			dimensions: dimensions.compactMap { key, value in
				configuration.excludedDimensions.contains(key) ? nil : Dimension(key: key, value: value)
			}
		)
		let result = state.withLockedValue { state -> RecordResult in
			guard !state.isShutDown else { return .rejected }
			if let index = state.entries.index(forKey: key) {
				state.entries.values[index].add(observation, at: date)
				return .accepted
			}
			var overflow: RecordResult = .accepted
			if state.entries.count >= configuration.maxKeys {
				state.overflows += 1
				overflow = .overflow(state.drain(), total: state.overflows)
			}
			state.entries[key] = Accumulator(observation, at: date)
			return overflow
		}
		switch result {
		case .accepted:
			return true
		case .rejected:
			return false
		case let .overflow(entries, total):
			write(entries, overflows: (total, date))
			return true
		}
	}

	private func write(_ entries: [AggregationKey: Accumulator], overflows: (total: Int, date: Date)?) {
		var points: [InfluxDBClient.Point] = []
		points.reserveCapacity(entries.count + 1)
		for (key, accumulator) in entries {
			points.append(
				.make(
					measurement: key.label,
					tags: [:],
					fields: accumulator.fields,
					unspecified: key.dimensions.map { ($0.key, .string($0.value)) },
					telemetryType: "metrics",
					labelsAsTags: labelsAsTags,
					date: accumulator.lastDate
				)
			)
		}
		if let overflows {
			points.append(
				.make(
					measurement: configuration.overflowLabel,
					tags: [:],
					fields: ["value": .int(overflows.total)],
					unspecified: dimensions.map { ($0.0, .string($0.1)) },
					telemetryType: "metrics",
					labelsAsTags: labelsAsTags,
					date: overflows.date
				)
			)
		}
		guard !points.isEmpty else { return }
		writer.write(points: points)
	}

	private struct State: Sendable {

		var entries: [AggregationKey: Accumulator] = [:]
		var overflows = 0
		var isShutDown = false

		mutating func drain() -> [AggregationKey: Accumulator] {
			defer { entries = [:] }
			return entries
		}
	}

	private enum RecordResult {

		case accepted
		case rejected
		case overflow([AggregationKey: Accumulator], total: Int)
	}
}

enum AggregatedNumber: Sendable, Equatable {

	case int(Int)
	case double(Double)
}

enum Observation: Sendable, Equatable {

	case sample(AggregatedNumber)
	case increment(AggregatedNumber, total: AggregatedNumber)
}

struct Dimension: Hashable, Sendable {

	let key: String
	let value: String
}

struct AggregationKey: Hashable, Sendable {

	let label: String
	let type: String
	let dimensions: [Dimension]
}

struct Accumulator: Sendable {

	private(set) var count: Int
	private(set) var stats: Stats
	private(set) var lastDate: Date

	init(_ observation: Observation, at date: Date) {
		count = 1
		lastDate = date
		switch observation {
		case let .sample(.int(value)):
			stats = .intSample(sum: value, min: value, max: value)
		case let .sample(.double(value)):
			stats = .doubleSample(sum: value, min: value, max: value)
		case let .increment(.int(delta), .int(total)):
			stats = .intCounter(sum: delta, total: total)
		case let .increment(.double(delta), .double(total)):
			stats = .doubleCounter(sum: delta, total: total)
		case let .increment(delta, total):
			preconditionFailure("Mixed counter value types: delta \(delta), total \(total)")
		}
	}

	mutating func add(_ observation: Observation, at date: Date) {
		switch (stats, observation) {
		case let (.intSample(sum, min, max), .sample(.int(value))):
			stats = .intSample(sum: sum &+ value, min: Swift.min(min, value), max: Swift.max(max, value))
		case let (.doubleSample(sum, min, max), .sample(.double(value))):
			stats = .doubleSample(sum: sum + value, min: Swift.min(min, value), max: Swift.max(max, value))
		case let (.intCounter(sum, _), .increment(.int(delta), .int(total))):
			stats = .intCounter(sum: sum &+ delta, total: total)
		case let (.doubleCounter(sum, _), .increment(.double(delta), .double(total))):
			stats = .doubleCounter(sum: sum + delta, total: total)
		default:
			// The key holds the metric type and each type has a single handler class, so shapes always match.
			preconditionFailure("Observation \(observation) does not match aggregate \(stats)")
		}
		count += 1
		lastDate = Swift.max(lastDate, date)
	}

	var fields: [String: InfluxDBClient.Point.FieldValue] {
		var fields: [String: InfluxDBClient.Point.FieldValue] = ["count": .int(count)]
		switch stats {
		case let .intSample(sum, min, max):
			fields["value"] = .int(Int((Double(sum) / Double(count)).rounded()))
			fields["min"] = .int(min)
			fields["max"] = .int(max)
		case let .doubleSample(sum, min, max):
			fields["value"] = .double(sum / Double(count))
			fields["min"] = .double(min)
			fields["max"] = .double(max)
		case let .intCounter(sum, total):
			fields["value"] = .int(total)
			fields["sum"] = .int(sum)
		case let .doubleCounter(sum, total):
			fields["value"] = .double(total)
			fields["sum"] = .double(sum)
		}
		return fields
	}

	enum Stats: Sendable, Equatable {

		case intSample(sum: Int, min: Int, max: Int)
		case doubleSample(sum: Double, min: Double, max: Double)
		case intCounter(sum: Int, total: Int)
		case doubleCounter(sum: Double, total: Double)
	}
}
