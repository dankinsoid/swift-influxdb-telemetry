import Foundation

public protocol InfluxDBPointsWriter: Sendable {

	func write(point: InfluxDBClient.Point, measurementID: UUID)
	/// Writes points that already carry their final timestamps; writers that batch should send them as one request.
	func write(points: [InfluxDBClient.Point])
	func close(measurementID: UUID)
}

public extension InfluxDBPointsWriter {

	func write(points: [InfluxDBClient.Point]) {
		let measurementID = UUID()
		for point in points {
			write(point: point, measurementID: measurementID)
		}
	}
}

package extension InfluxDBPointsWriter {

	func write(
		measurement: String,
		tags: [String: String],
		fields: [String: InfluxDBClient.Point.FieldValue],
		unspecified: [(String, InfluxDBClient.Point.FieldValue)],
		measurementID: UUID,
		telemetryType: String,
		labelsAsTags: LabelsSet,
		date: Date = Date()
	) {
		write(
			point: InfluxDBClient.Point.make(
				measurement: measurement,
				tags: tags,
				fields: fields,
				unspecified: unspecified,
				telemetryType: telemetryType,
				labelsAsTags: labelsAsTags,
				date: date
			),
			measurementID: measurementID
		)
	}
}

package extension InfluxDBClient.Point {

	static func make(
		measurement: String,
		tags: [String: String],
		fields: [String: InfluxDBClient.Point.FieldValue],
		unspecified: [(String, InfluxDBClient.Point.FieldValue)],
		telemetryType: String,
		labelsAsTags: LabelsSet,
		date: Date
	) -> InfluxDBClient.Point {
		let point = InfluxDBClient.Point(measurement)
		point.time(time: .date(date))
		point.addTag(key: "telemetry_type", value: telemetryType)
		for (key, value) in unspecified {
			if labelsAsTags.contains(key, in: measurement) {
				point.addTag(key: key, value: value.string)
			} else {
				point.addField(key: key, value: value)
			}
		}
		for (key, value) in tags {
			point.addTag(key: key, value: value)
		}
		for (key, value) in fields {
			point.addField(key: key, value: value)
		}
		return point
	}
}
