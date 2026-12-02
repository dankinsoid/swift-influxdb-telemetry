import Atomics
import Foundation
import InfluxDBSwift
import SwiftInfluxDBCore

protocol InfluxMetricValue: Sendable, ExpressibleByIntegerLiteral where AsAtomic.AtomicRepresentation.Value == AsAtomic {

    associatedtype AsAtomic: AtomicValue & ExpressibleByIntegerLiteral & Sendable
    static func fieldValue(from value: AsAtomic.AtomicRepresentation.Value) -> InfluxDBClient.Point.FieldValue
    static func loaded(from decodable: Decodable) -> AsAtomic?
    static func number(from value: AsAtomic) -> AggregatedNumber
    var number: AggregatedNumber { get }
}

protocol AnyInfluxMetricHandler: Sendable {
	var id: HandlerID { get }
	init(id: HandlerID, writer: InfluxDBPointsWriter, labelsAsTags: LabelsSet, aggregator: InfluxDBMetricsAggregator?)
}

final class InfluxMetricHandler<Value: InfluxMetricValue>: AnyInfluxMetricHandler {

	let id: HandlerID
	private let atomic = ManagedAtomic(0 as Value.AsAtomic)
	private let writer: InfluxDBPointsWriter
	private let uuid = UUID()
	private let labelsAsTags: LabelsSet
	private let aggregator: InfluxDBMetricsAggregator?
	private let isAccumulating: Bool

	init(
		id: HandlerID,
		writer: InfluxDBPointsWriter,
		labelsAsTags: LabelsSet,
		aggregator: InfluxDBMetricsAggregator?
	) {
		self.writer = writer
		self.id = id
		self.labelsAsTags = labelsAsTags
		self.aggregator = aggregator?.aggregates(label: id.label) == true ? aggregator : nil
		isAccumulating = HandlerID.accumulatingTypes.contains(id.type)
	}

	deinit {
		writer.close(measurementID: uuid)
	}

	/// `delta` is the increment of a counter type; samples ignore it.
	func modify(
		dimensions: [(String, String)],
		delta: Value = 0,
		_ operation: @Sendable @escaping (ManagedAtomic<Value.AsAtomic>) -> Void
	) {
		operation(self.atomic)
		let value = atomic.load(ordering: .relaxed)
		if let aggregator {
			let current = Value.number(from: value)
			let observation: Observation = isAccumulating ? .increment(delta.number, total: current) : .sample(current)
			if aggregator.record(label: id.label, type: id.type, dimensions: dimensions, observation: observation) {
				return
			}
		}
		write(value: value, dimensions: dimensions, date: Date())
	}

	private func write(value: Value.AsAtomic, dimensions: [(String, String)], date: Date) {
		writer.write(
			measurement: id.label,
			tags: [:],
			fields: ["value": Value.fieldValue(from: value)],
			unspecified: dimensions.map { ($0.0, .string($0.1)) },
			measurementID: uuid,
			telemetryType: "metrics",
			labelsAsTags: labelsAsTags,
			date: date
		)
	}
}

extension Int: InfluxMetricValue {

    static func fieldValue(from value: Int) -> InfluxDBSwift.InfluxDBClient.Point.FieldValue {
        .int(value)
    }

    static func loaded(from decodable: any Decodable) -> Int? {
        if let int = decodable as? any FixedWidthInteger {
            return Int(int)
        }
        return nil
    }

    static func number(from value: Int) -> AggregatedNumber {
        .int(value)
    }

    var number: AggregatedNumber {
        .int(self)
    }
}

extension Double: InfluxMetricValue {

    static func fieldValue(from value: UInt64) -> InfluxDBClient.Point.FieldValue {
        .double(Double(bitPattern: value))
    }

    static func loaded(from decodable: any Decodable) -> UInt64? {
        if let double = decodable as? any BinaryFloatingPoint {
            return Double(double).bitPattern
        }
        return nil
    }

    static func number(from value: UInt64) -> AggregatedNumber {
        .double(Double(bitPattern: value))
    }

    var number: AggregatedNumber {
        .double(self)
    }
}
